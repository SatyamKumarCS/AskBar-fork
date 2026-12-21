//
//  MeetingAudioCapture.swift
//  AskBar
//
//  Captures audio from running meeting/browser apps via ScreenCaptureKit,
//  transcribes it with SpeechAnalyzer on macOS 26+ (legacy SFSpeechRecognizer
//  below that), and exposes a rolling N-second transcript that AskBar can
//  inject into AI prompts as context.
//

import Foundation
import ScreenCaptureKit
import AVFoundation
import Speech
import Combine
import CoreMedia

/// The active audio sink, guarded so the ScreenCaptureKit callback can append
/// without hopping to the main actor (or racing a pause/restart). The sink is
/// captured before appending, so an in-flight buffer can never be delivered to
/// a newer recognition session.
nonisolated private final class AudioRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var sink: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private var lastBufferAt = Date.distantPast

    func setSink(_ sink: (@Sendable (AVAudioPCMBuffer) -> Void)?) {
        lock.lock()
        self.sink = sink
        if sink == nil { lastBufferAt = .distantPast }
        lock.unlock()
    }

    func resetTimestamp() {
        lock.lock()
        lastBufferAt = .distantPast
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let sink = self.sink
        if sink != nil { lastBufferAt = Date() }
        lock.unlock()
        sink?(buffer)
    }

    func lastBufferDate() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return lastBufferAt
    }
}

nonisolated private let meetingAudioRequestBox = AudioRequestBox()

@MainActor
final class MeetingAudioCapture: NSObject, ObservableObject {

    static let shared = MeetingAudioCapture()

    nonisolated static let defaultTargetAppBundleIDs = [
        "us.zoom.xos",                 // Zoom
        "com.google.Chrome",           // Chrome (Google Meet, etc.)
        "com.apple.Safari",            // Safari
        "com.microsoft.teams2",        // Microsoft Teams (new)
        "com.microsoft.teams",         // Microsoft Teams (classic)
        "com.webex.meetingmanager"     // Webex
    ]

    // MARK: - Published state
    @Published var isCapturing: Bool = false
    @Published var rollingTranscript: String = ""
    @Published private(set) var livePartial: String = ""
    @Published var permissionDenied: Bool = false
    @Published var lastError: String = ""
    @Published private(set) var isStarting: Bool = false
    @Published private(set) var isCapturingAllAudio: Bool = false
    @Published private(set) var transcriptionEngineName: String = "Legacy Speech"

    /// Fires once per finalized utterance. Used by the UI to drive the
    /// chat-style auto-send.
    let utterancePublisher = PassthroughSubject<String, Never>()

    // MARK: - Private
    private var stream: SCStream?
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var analyzerSession: AnyObject?
    private var debounceTimer: Timer?
    private let audioQueue = DispatchQueue(label: "askbar.meeting.audio")

    // Debounce state for detecting utterance boundaries from partial results.
    private var lastPartialText: String = ""
    private var lastPartialChangeAt: Date = .distantPast
    private var emittedPrefixForCurrentRequest: String = ""
    private var requestStartedAt: Date = .distantPast
    private let utteranceSilenceThreshold: TimeInterval = 1.5
    private let minUtteranceCharacters: Int = 2
    private let stuckRecognizerTimeout: TimeInterval = 8.0
    private let audioActivityWindow: TimeInterval = 2.0

    /// Invalidates callbacks from a recognition task that has been replaced,
    /// paused, or stopped.
    private var recognitionGeneration: UInt64 = 0
    private var isPaused = false
    private var desiredCapturing = false

    private var transcriptBuffer = RollingTranscriptBuffer()

    /// User-configurable rolling window length (seconds).
    private var bufferDuration: TimeInterval {
        let stored = UserDefaults.standard.double(forKey: "meetingBufferDuration")
        return stored > 0 ? stored : 60.0
    }

    // MARK: - Permission

    func requestPermission() async -> Bool {
        // SCShareableContent.current throws if the user hasn't granted
        // Screen & System Audio Recording permission. We use it as our gate.
        do {
            _ = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            )
            permissionDenied = false
            return true
        } catch {
            permissionDenied = true
            lastError = "Screen & System Audio Recording permission required. Grant it in System Settings > Privacy & Security > Screen & System Audio Recording."
            return false
        }
    }

    // MARK: - Start / stop

    func startCapture(targetAppBundleIDs: [String] = MeetingAudioCapture.defaultTargetAppBundleIDs) async {
        guard !isCapturing, !isStarting else { return }

        isStarting = true
        desiredCapturing = true
        lastError = ""
        isCapturingAllAudio = false
        defer { isStarting = false }

        let hasPermission = await requestPermission()
        guard desiredCapturing else { return }
        guard hasPermission else {
            desiredCapturing = false
            return
        }

        // Speech recognition authorization.
        let speechAuth = await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
        guard desiredCapturing else { return }
        guard speechAuth == .authorized else {
            lastError = "Speech recognition permission denied for Meeting Mode."
            desiredCapturing = false
            return
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            )
            guard desiredCapturing else { return }

            guard let display = content.displays.first else {
                lastError = "No display found for audio capture."
                desiredCapturing = false
                return
            }

            let targetApps = content.applications.filter { app in
                targetAppBundleIDs.contains(app.bundleIdentifier)
            }

            let filter: SCContentFilter
            if targetApps.isEmpty {
                // Fallback: capture everything on the display (audio only).
                filter = SCContentFilter(display: display, excludingWindows: [])
            } else {
                filter = SCContentFilter(
                    display: display,
                    including: targetApps,
                    exceptingWindows: []
                )
            }

            let config = SCStreamConfiguration()
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 16000
            config.channelCount = 1
            // No .screen output is registered. Keep the video surface tiny so
            // ScreenCaptureKit does not allocate a default 1080p pipeline.
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)

            let newStream = SCStream(filter: filter, configuration: config, delegate: self)
            try newStream.addStreamOutput(
                self,
                type: .audio,
                sampleHandlerQueue: audioQueue
            )
            try await newStream.startCapture()

            // The user may have pressed Stop while permission prompts or
            // capture startup were in flight.
            guard desiredCapturing else {
                try? await newStream.stopCapture()
                teardownRecognition()
                return
            }

            self.stream = newStream
            isCapturing = true
            isPaused = false
            isCapturingAllAudio = targetApps.isEmpty
            transcriptBuffer.removeAll()
            rollingTranscript = ""
            setupSpeechRecognition()
            lastError = ""

        } catch {
            teardownRecognition()
            stream = nil
            isCapturing = false
            isPaused = false
            isCapturingAllAudio = false
            desiredCapturing = false
            lastError = "Capture failed: \(error.localizedDescription)"
        }
    }

    func stopCapture() async {
        desiredCapturing = false
        guard isCapturing || isStarting || stream != nil
                || recognitionTask != nil || recognitionRequest != nil else {
            return
        }

        // Emit the last partial before tearing down so manual stops do not
        // silently drop the final words.
        if isCapturing, !lastPartialText.isEmpty {
            flushUtterance(currentText: lastPartialText, restart: false, publish: true)
        }

        if let stream {
            try? await stream.stopCapture()
        }
        stream = nil
        teardownRecognition()
        isCapturing = false
        isPaused = false
        isCapturingAllAudio = false
        transcriptBuffer.removeAll()
        rollingTranscript = ""
        lastError = ""
    }

    func toggle() async {
        if isCapturing || isStarting {
            await stopCapture()
        } else {
            await startCapture()
        }
    }

    /// Tear down the SFSpeechRecognizer (but keep the SCStream running) so the
    /// user microphone can take over the system recognition slot. Buffers
    /// arriving on the SCStream callback during this window are dropped.
    func pauseRecognizer() {
        guard isCapturing, !isPaused else { return }
        isPaused = true
        if !lastPartialText.isEmpty {
            flushUtterance(currentText: lastPartialText, restart: false, publish: false)
        }
        teardownRecognition()
    }

    /// Re-create the SFSpeechRecognizer and resume transcribing the SCStream
    /// audio. Safe to call repeatedly; no-ops if not capturing or paused.
    func resumeRecognizer() {
        guard isCapturing, isPaused else { return }
        isPaused = false
        guard recognitionTask == nil, analyzerSession == nil else { return }
        setupSpeechRecognition()
    }

    // MARK: - Speech recognition

    private func setupSpeechRecognition() {
        guard isCapturing, !isPaused else { return }

        teardownRecognition()
        let generation = recognitionGeneration

        lastPartialText = ""
        emittedPrefixForCurrentRequest = ""
        livePartial = ""
        lastPartialChangeAt = Date()
        requestStartedAt = Date()
        meetingAudioRequestBox.resetTimestamp()

        if #available(macOS 26.0, *) {
            setupSpeechAnalyzer(generation: generation)
        } else {
            setupLegacySpeechRecognition(generation: generation)
        }
    }

    @available(macOS 26.0, *)
    private func setupSpeechAnalyzer(generation: UInt64) {
        transcriptionEngineName = "SpeechAnalyzer"
        let mode = MeetingLanguageMode.current

        Task { @MainActor in
            do {
                let prepared = try await SpeechAnalyzerMeetingSession.prepare(
                    localeID: mode.speechAnalyzerLocaleID
                )
                guard recognitionGeneration == generation, isCapturing, !isPaused else { return }

                let session = SpeechAnalyzerMeetingSession(
                    locale: prepared.locale,
                    format: prepared.format,
                    onPartial: { [weak self] text in
                        guard let self, self.recognitionGeneration == generation else { return }
                        self.handleAnalyzerPartial(text)
                    },
                    onFinal: { [weak self] text in
                        guard let self, self.recognitionGeneration == generation else { return }
                        self.handleAnalyzerFinal(text)
                    },
                    onSpeechEnd: { [weak self] text in
                        guard let self, self.recognitionGeneration == generation else { return }
                        self.handleAnalyzerFinal(text)
                    },
                    onError: { [weak self] error in
                        guard let self, self.recognitionGeneration == generation else { return }
                        self.lastError = "SpeechAnalyzer error: \(error.localizedDescription)"
                        guard self.isCapturing, !self.isPaused else { return }
                        self.teardownRecognition()
                        try? await Task.sleep(nanoseconds: 600_000_000)
                        guard self.isCapturing, !self.isPaused else { return }
                        self.setupSpeechRecognition()
                    }
                )
                analyzerSession = session
                meetingAudioRequestBox.setSink { buffer in
                    session.append(buffer)
                }
            } catch {
                guard recognitionGeneration == generation, isCapturing, !isPaused else { return }
                lastError = "SpeechAnalyzer unavailable (\(error.localizedDescription)); using legacy speech."
                setupLegacySpeechRecognition(generation: generation)
            }
        }
    }

    private func handleAnalyzerPartial(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastPartialText = trimmed
        lastPartialChangeAt = Date()
        livePartial = trimmed
        rollingTranscript = bufferText(appendingPartial: trimmed)
        lastError = ""
    }

    private func handleAnalyzerFinal(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        livePartial = ""
        lastPartialText = ""
        // SpeechAnalyzer finals are already segmented utterance results, so
        // emit them directly instead of the legacy debounce/restart path.
        appendToBuffer(trimmed)
        utterancePublisher.send(trimmed)
    }

    private func setupLegacySpeechRecognition(generation: UInt64) {
        transcriptionEngineName = "Legacy Speech"
        let localeID = MeetingLanguageMode.current.legacyLocaleID
        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeID))
        speechRecognizer = recognizer
        recognizer?.defaultTaskHint = .dictation

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = false
        recognitionRequest = request
        meetingAudioRequestBox.setSink { buffer in
            request.append(buffer)
        }

        // Debounce timer drives utterance-boundary detection from partial
        // results, because SFSpeechRecognizer rarely emits isFinal on a
        // continuous meeting audio stream.
        let timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.recognitionGeneration == generation else { return }
                self.checkForUtteranceBoundary()
            }
        }
        debounceTimer = timer
        RunLoop.main.add(timer, forMode: .common)

        recognitionTask = recognizer?.recognitionTask(with: request) { [weak self] result, error in
            guard let self = self else { return }
            Task { @MainActor in
                guard self.recognitionGeneration == generation else { return }

                if let result = result {
                    let text = result.bestTranscription.formattedString
                    let isFinal = result.isFinal
                    if isFinal {
                        // Flush whatever new text we haven't emitted yet.
                        self.livePartial = ""
                        self.flushUtterance(currentText: text, restart: self.isCapturing)
                    } else {
                        if text != self.lastPartialText {
                            self.lastPartialText = text
                            self.lastPartialChangeAt = Date()
                            if !text.isEmpty { self.lastError = "" }
                        }
                        self.livePartial = text
                        // Show partial in the rolling buffer too so the live
                        // preview feels responsive.
                        self.rollingTranscript = self.bufferText(appendingPartial: text)
                    }
                }

                if let error = error {
                    let nsError = error as NSError
                    let isBenign = [301, 203, 216, 1110, 1100, 1101, 1107].contains(nsError.code)
                    if !isBenign {
                        self.lastError = "Speech error: \(error.localizedDescription)"
                    }
                    // The recognition task is now dead. If we're still
                    // capturing and not paused, bring it back.
                    guard self.isCapturing, !self.isPaused else { return }
                    self.teardownRecognition()
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    guard self.isCapturing, !self.isPaused else { return }
                    self.setupSpeechRecognition()
                }
            }
        }
    }

    private func teardownRecognition() {
        recognitionGeneration &+= 1
        debounceTimer?.invalidate()
        debounceTimer = nil
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest = nil

        if #available(macOS 26.0, *),
           let session = analyzerSession as? SpeechAnalyzerMeetingSession {
            analyzerSession = nil
            Task { await session.shutdown() }
        } else {
            analyzerSession = nil
        }

        meetingAudioRequestBox.setSink(nil)
        livePartial = ""
        lastPartialText = ""
        emittedPrefixForCurrentRequest = ""
    }

    private func checkForUtteranceBoundary() {
        guard isCapturing, !isPaused else { return }

        // Recovery: if audio is still arriving but the recognizer has produced
        // nothing for several seconds, it's almost certainly stuck. Do not
        // restart during intentional silence.
        let audioIsRecent = Date().timeIntervalSince(meetingAudioRequestBox.lastBufferDate()) < audioActivityWindow
        if lastPartialText.isEmpty,
           audioIsRecent,
           Date().timeIntervalSince(requestStartedAt) >= stuckRecognizerTimeout {
            teardownRecognition()
            setupSpeechRecognition()
            return
        }

        let current = lastPartialText
        let newText = current.dropFirst(emittedPrefixForCurrentRequest.count)
        let trimmedNew = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedNew.count >= minUtteranceCharacters else { return }
        // Only flush if the partial hasn't grown in `utteranceSilenceThreshold` seconds.
        guard Date().timeIntervalSince(lastPartialChangeAt) >= utteranceSilenceThreshold else { return }

        flushUtterance(currentText: current, restart: true)
    }

    private func flushUtterance(currentText: String, restart: Bool, publish: Bool = true) {
        livePartial = ""
        let newPortion = String(currentText.dropFirst(emittedPrefixForCurrentRequest.count))
        let trimmed = newPortion.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            appendToBuffer(trimmed)
            if publish {
                utterancePublisher.send(trimmed)
            }
        }
        emittedPrefixForCurrentRequest = currentText

        guard restart, isCapturing, !isPaused else { return }

        // Tear down current request/task and start fresh so the partial
        // counter resets and we don't keep re-emitting the same prefix.
        teardownRecognition()
        setupSpeechRecognition()
    }

    // MARK: - Rolling buffer

    private func appendToBuffer(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let now = Date()
        transcriptBuffer.append(trimmed, at: now, retaining: bufferDuration)
        rollingTranscript = transcriptBuffer.joined()
    }

    private func bufferText(appendingPartial partial: String) -> String {
        transcriptBuffer.prune(now: Date(), retaining: bufferDuration)
        return transcriptBuffer.preview(appendingPartial: partial)
    }

    // MARK: - Prompt context

    func getContextForPrompt() -> String {
        transcriptBuffer.prune(now: Date(), retaining: bufferDuration)
        let snapshot = transcriptBuffer.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !snapshot.isEmpty else { return "" }
        return """
        [Meeting context — last \(Int(bufferDuration)) seconds of conversation:]
        \(snapshot)
        [End of meeting context]
        """
    }

    // MARK: - Stream teardown

    private func handleStreamStopped(_ stoppedStream: SCStream, error: Error) {
        guard stream === stoppedStream else { return }
        stream = nil
        isCapturing = false
        isPaused = false
        isCapturingAllAudio = false
        desiredCapturing = false
        teardownRecognition()
        transcriptBuffer.removeAll()
        rollingTranscript = ""
        lastError = "Capture stopped: \(error.localizedDescription)"
    }
}

// MARK: - SCStreamDelegate

extension MeetingAudioCapture: SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            MeetingAudioCapture.shared.handleStreamStopped(stream, error: error)
        }
    }
}

// MARK: - SCStreamOutput

extension MeetingAudioCapture: SCStreamOutput {
    nonisolated func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .audio else { return }
        guard let pcmBuffer = sampleBuffer.askBarPCMBuffer() else { return }
        meetingAudioRequestBox.append(pcmBuffer)
    }
}
