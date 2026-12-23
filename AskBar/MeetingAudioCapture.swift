//
//  MeetingAudioCapture.swift
//  AskBar
//
//  Captures audio from running meeting/browser apps via ScreenCaptureKit,
//  transcribes it offline with the bundled Whisper + Silero VAD engine (or,
//  if selected, the Groq → WhisperKit engine on the same VAD segments), and
//  exposes a rolling N-second transcript that AskBar can inject into AI
//  prompts as context.
//

import Foundation
import ScreenCaptureKit
import AVFoundation
import Combine
import CoreMedia

/// The active audio sink, guarded so the ScreenCaptureKit callback can append
/// without hopping to the main actor (or racing a pause/restart). The sink is
/// captured before appending, so an in-flight buffer can never be delivered to
/// a newer recognition session.
nonisolated private final class AudioRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var sink: (@Sendable (AVAudioPCMBuffer) -> Void)?

    func setSink(_ sink: (@Sendable (AVAudioPCMBuffer) -> Void)?) {
        lock.lock()
        self.sink = sink
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let sink = self.sink
        lock.unlock()
        sink?(buffer)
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
    @Published var permissionDenied: Bool = false
    @Published var lastError: String = ""
    @Published private(set) var isStarting: Bool = false
    @Published private(set) var isCapturingAllAudio: Bool = false
    @Published private(set) var transcriptionEngineName: String = "Qwen3-ASR (offline)"

    /// Fires once per finalized utterance. Used by the UI to drive the
    /// chat-style auto-send.
    let utterancePublisher = PassthroughSubject<String, Never>()
    /// Timing metrics for the most recently published finalized utterance.
    private(set) var lastUtteranceTiming: UtteranceTiming?

    // MARK: - Private
    private var stream: SCStream?
    private var whisperSession: WhisperMeetingSession?
    private var shutdownTask: Task<Void, Never>?
    /// Alternative-engine transcriptions run concurrently but publish in
    /// spoken order by awaiting the previous one.
    private var segmentChain: Task<Void, Never>?
    private let audioQueue = DispatchQueue(label: "askbar.meeting.audio")

    /// Invalidates callbacks from a recognition task that has been replaced,
    /// paused, or stopped.
    private var recognitionGeneration: UInt64 = 0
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
            isCapturingAllAudio = targetApps.isEmpty
            transcriptBuffer.removeAll()
            rollingTranscript = ""
            await setupSpeechRecognition()
            guard desiredCapturing else {
                try? await newStream.stopCapture()
                stream = nil
                await teardownRecognitionAndWait()
                isCapturing = false
                isCapturingAllAudio = false
                return
            }
            lastError = ""

        } catch {
            await teardownRecognitionAndWait()
            stream = nil
            isCapturing = false
            isCapturingAllAudio = false
            desiredCapturing = false
            lastError = "Capture failed: \(error.localizedDescription)"
        }
    }

    func stopCapture() async {
        desiredCapturing = false
        guard isCapturing || isStarting || stream != nil || whisperSession != nil || shutdownTask != nil else {
            return
        }

        if let stream {
            try? await stream.stopCapture()
        }
        stream = nil
        await teardownRecognitionAndWait()
        isCapturing = false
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

    // MARK: - Speech recognition

    private func setupSpeechRecognition() async {
        guard isCapturing else { return }

        await teardownRecognitionAndWait()
        guard isCapturing, desiredCapturing else { return }
        let generation = recognitionGeneration

        let engine = MeetingTranscriptionEngine.current
        transcriptionEngineName = engine.statusName

        guard let assets = WhisperModelLocator.urls() else {
            lastError = "Offline speech model missing from the app bundle."
            return
        }

        let mode = MeetingLanguageMode.current
        var onSegment: WhisperMeetingSession.SegmentHandler?
        if engine == .whisper {
            WhisperKitManager.shared.prepareIfDownloaded()
            onSegment = { [weak self] samples, pauseDetectedNs in
                guard let self, self.recognitionGeneration == generation else { return }
                self.handleSpeechSegment(samples, pauseDetectedNs: pauseDetectedNs, generation: generation)
            }
        }
        let session = WhisperMeetingSession(
            modelURL: assets.model,
            vadModelURL: assets.vad,
            languageCode: mode.whisperLanguageCode,
            initialPrompt: mode.whisperInitialPrompt,
            onFinal: { [weak self] text, timing in
                guard let self, self.recognitionGeneration == generation else { return }
                self.handleWhisperFinal(text, timing: timing)
            },
            onSegment: onSegment,
            onError: { [weak self] message in
                guard let self, self.recognitionGeneration == generation else { return }
                self.lastError = message
            }
        )
        whisperSession = session
        meetingAudioRequestBox.setSink { buffer in
            session.append(buffer)
        }
        session.preload()
    }

    /// Alternative engine: Groq → WhisperKit → this segment's Qwen3-ASR text.
    private func handleSpeechSegment(_ samples: [Float], pauseDetectedNs: UInt64, generation: UInt64) {
        guard let session = whisperSession else { return }
        let mode = MeetingLanguageMode.current
        let language = mode.alternativeWhisperLanguageCode
        let prompt = MeetingLanguageMode.english.whisperInitialPrompt
        let previous = segmentChain
        segmentChain = Task { [weak self] in
            let text = await AccurateTranscriber.shared.transcribe(
                samples: samples,
                language: language,
                prompt: prompt,
                localPrompt: prompt,
                fallback: { await session.transcribeOffline(samples) }
            )
            await previous?.value
            guard let self, self.recognitionGeneration == generation, let text else { return }
            let readyNs = DispatchTime.now().uptimeNanoseconds
            let timing = UtteranceTiming(
                audioSeconds: Double(samples.count) / 16_000,
                pauseToTranscriptMs: UtteranceTiming.elapsedMs(from: pauseDetectedNs, to: readyNs),
                transcriptReadyNs: readyNs
            )
            self.handleWhisperFinal(text, timing: timing)
        }
    }

    private func handleWhisperFinal(_ text: String, timing: UtteranceTiming) {
        let trimmed = MeetingLanguageMode.current.displayTranscript(text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastUtteranceTiming = timing
        appendToBuffer(trimmed)
        utterancePublisher.send(trimmed)
    }

    private func teardownRecognition() {
        recognitionGeneration &+= 1
        segmentChain = nil
        let session = whisperSession
        whisperSession = nil
        meetingAudioRequestBox.setSink(nil)
        if let session {
            let previous = shutdownTask
            shutdownTask = Task {
                await previous?.value
                await session.shutdown()
            }
        }
    }

    private func teardownRecognitionAndWait() async {
        teardownRecognition()
        if let task = shutdownTask {
            await task.value
            if shutdownTask == task { shutdownTask = nil }
        }
    }

    // MARK: - Rolling buffer

    private func appendToBuffer(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let now = Date()
        transcriptBuffer.append(trimmed, at: now, retaining: bufferDuration)
        rollingTranscript = transcriptBuffer.joined()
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
