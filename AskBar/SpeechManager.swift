//
//  SpeechManager.swift
//  AskBar
//

import Foundation
import Combine
import Speech
import AVFoundation

@MainActor
final class SpeechManager: ObservableObject {
    static let shared = SpeechManager()

    @Published var transcript: String = ""
    @Published var isRecording: Bool = false
    @Published private(set) var isStarting: Bool = false
    @Published var errorMessage: String?

    /// Caller sets this to the current text-field value before invoking
    /// `startRecording()`/`toggle()`. Recognized speech is appended to it
    /// instead of replacing whatever the user already typed.
    var baseText: String = ""

    /// Called on the main actor immediately before a recognition task starts,
    /// after permissions have been granted. Used to free the system recognition
    /// slot before opening the microphone.
    var onWillStart: (() -> Void)?

    /// Called on the main actor whenever a recording attempt ends or fails.
    var onDidStop: (() -> Void)?

    private let audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var startWatchdog: Timer?
    private var tapInstalled = false
    /// Set synchronously when a recording is requested and cleared on stop, so
    /// a stop during a permission prompt cancels the pending start.
    private var desiredRecording = false

    func toggle() {
        if isRecording {
            stopRecording()
        } else {
            Task { await startRecording() }
        }
    }

    func startRecording() async {
        guard !isRecording, !isStarting else { return }
        isStarting = true
        desiredRecording = true
        defer { isStarting = false }
        errorMessage = nil

        let recognizer = SFSpeechRecognizer(
            locale: Locale(identifier: MeetingLanguageMode.current.legacyLocaleID)
        )
        guard let recognizer, recognizer.isAvailable else {
            errorMessage = "Speech recognizer not available"
            desiredRecording = false
            return
        }

        // Request speech permission
        let speechAuth = await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
        guard desiredRecording else { return }
        guard speechAuth == .authorized else {
            errorMessage = "Speech recognition permission denied. Enable it in System Settings > Privacy & Security > Speech Recognition."
            desiredRecording = false
            return
        }

        // Request mic permission (macOS uses AVCaptureDevice for mic)
        let micAuth: Bool = await withCheckedContinuation { cont in
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                cont.resume(returning: true)
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    cont.resume(returning: granted)
                }
            default:
                cont.resume(returning: false)
            }
        }
        guard desiredRecording else { return }
        guard micAuth else {
            errorMessage = "Microphone permission denied. Enable it in System Settings > Privacy & Security > Microphone."
            desiredRecording = false
            return
        }

        onWillStart?()
        guard desiredRecording else {
            onDidStop?()
            return
        }
        do {
            try beginAudioSession(recognizer: recognizer)
            isRecording = true
            armStartWatchdog()
        } catch {
            errorMessage = error.localizedDescription
            desiredRecording = false
            removeTapIfNeeded()
            cleanup()
            onDidStop?()
        }
    }

    private func beginAudioSession(recognizer: SFSpeechRecognizer) throws {
        // Cancel previous task
        task?.cancel()
        task = nil
        silenceTimer?.invalidate()
        silenceTimer = nil
        startWatchdog?.invalidate()
        startWatchdog = nil

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        self.request = req

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)

        // Capture the request locally: the tap runs on the real-time audio
        // thread and must never read mutable main-actor state.
        removeTapIfNeeded()
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            req.append(buffer)
        }
        tapInstalled = true

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            removeTapIfNeeded()
            request = nil
            throw error
        }

        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                // Ignore callbacks from a task that has already been replaced.
                guard self.request === req else { return }

                if let result = result {
                    startWatchdog?.invalidate()
                    startWatchdog = nil

                    let spoken = result.bestTranscription.formattedString
                    let combined: String
                    if self.baseText.isEmpty {
                        combined = spoken
                    } else if spoken.isEmpty {
                        combined = self.baseText
                    } else {
                        combined = self.baseText + " " + spoken
                    }
                    let trimmed = combined.trimmingCharacters(in: .whitespaces)
                    // Never let a late/empty recognition callback erase what
                    // the user has already captured.
                    if !trimmed.isEmpty || self.transcript.isEmpty {
                        self.transcript = trimmed
                    }

                    // Voice-Activity-Detection auto-stop
                    self.silenceTimer?.invalidate()
                    self.silenceTimer = nil
                    if result.isFinal {
                        self.stopRecording()
                    } else {
                        let autoStop = (UserDefaults.standard.object(forKey: "micAutoStop") as? Bool) ?? true
                        if autoStop {
                            let timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
                                Task { @MainActor [weak self] in
                                    self?.stopRecording()
                                }
                            }
                            self.silenceTimer = timer
                            RunLoop.main.add(timer, forMode: .common)
                        }
                    }
                }

                if let error = error {
                    let nsError = error as NSError
                    let isBenign = (nsError.code == 301 || nsError.code == 203 || nsError.code == 216 || nsError.code == 1110)
                    if !isBenign {
                        self.errorMessage = "Speech error: \(error.localizedDescription)"
                    }
                    self.stopRecording()
                }
            }
        }
    }

    func stopRecording() {
        desiredRecording = false
        guard isRecording || isStarting || tapInstalled || request != nil else { return }

        silenceTimer?.invalidate()
        silenceTimer = nil
        startWatchdog?.invalidate()
        startWatchdog = nil

        if audioEngine.isRunning {
            audioEngine.stop()
        }
        removeTapIfNeeded()
        request?.endAudio()
        cleanup()
        isRecording = false
        onDidStop?()
    }

    private func armStartWatchdog() {
        startWatchdog?.invalidate()
        // If the user grants permission but never speaks, don't leave the
        // microphone open forever.
        let timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.isRecording else { return }
                let hasContent = !self.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if !hasContent {
                    self.stopRecording()
                }
            }
        }
        startWatchdog = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func removeTapIfNeeded() {
        guard tapInstalled else { return }
        audioEngine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
    }

    private func cleanup() {
        request = nil
        task?.cancel()
        task = nil
    }
}
