//
//  WhisperMeetingTranscriber.swift
//  AskBar
//
//  Offline meeting transcription backed by the bundled whisper.cpp engine
//  (large-v3-turbo q5_0) and Silero VAD. Everything is loaded from the app
//  bundle: no model downloads, no external process, no network.
//
//  ScreenCaptureKit buffers feed a serial queue that runs Silero VAD to find
//  utterance boundaries, then transcribes each utterance with the active
//  language prompt. Only finalized utterances are handed back to
//  MeetingAudioCapture. With the alternative engine selected, the finished
//  VAD segments themselves are handed back instead (see AccurateTranscriber),
//  and Qwen3-ASR only runs on request as the fallback.
//

import Foundation
import AVFoundation
import OSLog
import crispasr

/// Per-utterance monotonic latency metrics captured without logging transcript text.
struct UtteranceTiming: Sendable, Equatable {
    let audioSeconds: Double
    let pauseToTranscriptMs: Double
    let transcriptReadyNs: UInt64

    static func elapsedMs(from startNs: UInt64, to endNs: UInt64) -> Double {
        guard endNs >= startNs else { return 0 }
        return Double(endNs - startNs) / 1_000_000.0
    }
}

private let meetingTimingLogger = Logger(subsystem: "com.aryankinha.AskBar", category: "timing")

/// Resolves the bundled speech models. Both the Qwen3-ASR GGUF model and the
/// Silero VAD model are copied into the app's Resources by Xcode.
enum WhisperModelLocator {
    static let modelResourceName = "qwen3-asr-0.6b-q4_k"
    static let modelExtension = "gguf"
    static let vadResourceName = "ggml-silero-v6.2.0"
    static let vadExtension = "bin"

    static func urls(in bundle: Bundle = .main) -> (model: URL, vad: URL)? {
        guard let model = locate(modelResourceName, ext: modelExtension, in: bundle),
              let vad = locate(vadResourceName, ext: vadExtension, in: bundle) else {
            return nil
        }
        return (model, vad)
    }

    private static func locate(_ name: String, ext: String, in bundle: Bundle) -> URL? {
        bundle.url(forResource: name, withExtension: ext)
            ?? bundle.url(
                forResource: name,
                withExtension: ext,
                subdirectory: "Models"
            )
    }
}

/// Pure post-processing for Whisper segments: removes prompt echoes,
/// non-speech tags, and turbo-style repetition loops without rewriting words.
enum WhisperTextSanitizer {
    static let maxUtteranceChars = 1_000

    private static let promptFragments = [
        "technical terms:",
        "hinglish in roman script",
        "write roman hinglish in latin script",
        "hum sram cache use kar rahe hain"
    ]

    private static let noiseMarkers: Set<String> = [
        "[blank_audio]", "(blank audio)", "[silence]", "(silence)",
        "[music]", "(music)", "♪", "[inaudible]", "(inaudible)",
        "[applause]", "(applause)", "[laughter]", "(laughter)"
    ]

    static func sanitize(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        text = text.replacingOccurrences(
            of: "\\s+",
            with: " ",
            options: .regularExpression
        )
        let lower = text.lowercased()
        guard !lower.isEmpty else { return nil }

        // Never surface prompt echoes or non-speech markers as meeting text.
        if promptFragments.contains(where: { lower.contains($0) }) {
            return nil
        }
        if noiseMarkers.contains(lower) { return nil }

        text = collapseRepetitionLoops(in: text)
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        if text.count > maxUtteranceChars {
            text = String(text.prefix(maxUtteranceChars))
        }
        return text
    }

    /// Collapses runs of 3+ identical consecutive words or short phrases
    /// (1–6 words) that Whisper large-v3-turbo occasionally emits on pauses or
    /// code-switched audio. Leaves natural doubles like "very very" intact.
    private static func collapseRepetitionLoops(in text: String) -> String {
        let words = text.split(separator: " ").map(String.init)
        guard words.count >= 3 else { return text }

        var result = words
        var changed = true
        while changed {
            changed = false
            let maxSpan = min(6, result.count / 3)
            if maxSpan < 1 { break }
            outer: for span in 1...maxSpan {
                var i = 0
                while i + span * 3 <= result.count {
                    let pattern = result[i..<i + span].map { normalizedToken($0) }
                    if !pattern.allSatisfy({ $0.isEmpty }) {
                        var repeats = 1
                        while i + (repeats + 1) * span <= result.count {
                            let next = result[i + repeats * span..<i + (repeats + 1) * span]
                                .map { normalizedToken($0) }
                            if next == pattern {
                                repeats += 1
                            } else {
                                break
                            }
                        }
                        if repeats >= 3 {
                            result.removeSubrange((i + span)..<(i + repeats * span))
                            changed = true
                            break outer
                        }
                    }
                    i += 1
                }
            }
        }
        return result.joined(separator: " ")
    }

    private static func normalizedToken(_ token: String) -> String {
        token.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    }
}

final class WhisperMeetingSession: @unchecked Sendable {
    typealias TextHandler = @MainActor @Sendable (String, UtteranceTiming) -> Void
    typealias ErrorHandler = @MainActor @Sendable (String) -> Void
    /// Receives each finished VAD segment (16 kHz mono) and the uptime at
    /// which its closing pause was detected.
    typealias SegmentHandler = @MainActor @Sendable ([Float], UInt64) -> Void

    // MARK: - VAD tuning

    private static let sampleRate = 16_000
    private static let vadWindowSamples = 512           // 32 ms at 16 kHz
    private static let speechThreshold: Float = 0.42    // catches quieter remote Opus audio
    private static let prerollSamples = 512 * 10        // ~320 ms before speech onset
    private static let minSpeechChunks = 4              // ~128 ms of detected speech
    private static let minSilenceChunks = 20            // ~640 ms pause ends an utterance (snappier live replies)
    private static let speechPadChunks = 6              // ~192 ms trailing audio kept
    private static let maxUtteranceSamples = 16_000 * 25
    private static let splitSearchTailChunks = 94       // ~3 s tail scanned for quietest cut

    // MARK: - Configuration

    private let modelURL: URL
    private let vadModelURL: URL
    private let languageCode: String
    private let initialPrompt: String
    private let onFinal: TextHandler
    private let onSegment: SegmentHandler?
    private let onError: ErrorHandler

    // MARK: - Queue + shared state

    private let audioQueue = DispatchQueue(
        label: "askbar.meeting.whisper",
        qos: .userInitiated
    )
    private let stateLock = NSLock()
    private var pendingSamples: [Float] = []
    private var drainScheduled = false
    private var acceptingInput = true
    private var shutdownRequested = false

    private let converterLock = NSLock()
    private var converter: AVAudioConverter?

    // MARK: - Audio-queue owned state

    private var session: OpaquePointer?
    private var vadContext: OpaquePointer?
    private var vadRemainder: [Float] = []
    private var preroll: [Float] = []
    private var utterance: [Float] = []
    private var utteranceProbs: [Float] = []
    private var isSpeaking = false
    private var speechChunks = 0
    private var trailingSilenceChunks = 0
    private var didInstallLogRedirect = false

    // MARK: - Init

    init(modelURL: URL,
         vadModelURL: URL,
         languageCode: String,
         initialPrompt: String,
         onFinal: @escaping TextHandler,
         onSegment: SegmentHandler? = nil,
         onError: @escaping ErrorHandler) {
        self.modelURL = modelURL
        self.vadModelURL = vadModelURL
        self.languageCode = languageCode
        self.initialPrompt = initialPrompt
        self.onFinal = onFinal
        self.onSegment = onSegment
        self.onError = onError
    }

    // MARK: - Public API

    /// Called from the ScreenCaptureKit audio callback. Extracts 16 kHz mono
    /// Float32 samples and hands them to the serial processing queue.
    func append(_ buffer: AVAudioPCMBuffer) {
        guard let samples = extractSamples(buffer), !samples.isEmpty else { return }

        stateLock.lock()
        guard acceptingInput, !shutdownRequested else {
            stateLock.unlock()
            return
        }
        pendingSamples.append(contentsOf: samples)
        let shouldSchedule = !drainScheduled
        if shouldSchedule { drainScheduled = true }
        stateLock.unlock()

        if shouldSchedule {
            audioQueue.async { [weak self] in
                self?.drain()
            }
        }
    }

    /// Warms up the Whisper and Silero VAD contexts on the processing queue so
    /// the first utterance isn't delayed by Metal shader and weight loading.
    func preload() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let stopped = self.shutdownRequested
            self.stateLock.unlock()
            guard !stopped else { return }
            if !self.ensureResourcesLoaded() {
                self.clearPendingAndStopDraining()
            }
        }
    }

    /// Stops accepting audio and awaits release of the Whisper and VAD
    /// contexts once any in-flight inference finishes. Safe to call repeatedly.
    func shutdown() async {
        stateLock.lock()
        acceptingInput = false
        shutdownRequested = true
        pendingSamples.removeAll(keepingCapacity: false)
        let shouldSchedule = !drainScheduled
        if shouldSchedule { drainScheduled = true }
        stateLock.unlock()

        if shouldSchedule {
            audioQueue.async { [weak self] in
                self?.drain()
            }
        }

        // Wait for any in-flight drain/release to finish so a rapid restart
        // never keeps two Whisper contexts resident at once.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            audioQueue.async {
                continuation.resume()
            }
        }
    }

    /// Transcribes one segment with the offline Qwen3-ASR model on the
    /// processing queue. Used as the fallback when the alternative engine
    /// cannot produce text; returns nil once the session is shut down.
    func transcribeOffline(_ samples: [Float]) async -> String? {
        await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            audioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                self.stateLock.lock()
                let stopped = self.shutdownRequested
                self.stateLock.unlock()
                guard !stopped else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: self.transcribe(samples))
            }
        }
    }

    // MARK: - Sample extraction

    private func extractSamples(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return nil }

        if buffer.format.commonFormat == .pcmFormatFloat32,
           buffer.format.sampleRate == Double(Self.sampleRate),
           buffer.format.channelCount == 1,
           let channel = buffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: channel, count: frameCount))
        }

        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(Self.sampleRate),
            channels: 1,
            interleaved: false
        ) else {
            return nil
        }

        converterLock.lock()
        defer { converterLock.unlock() }

        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
        }
        guard let converter else { return nil }

        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(frameCount) * ratio + 1024)
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            return nil
        }

        var fed = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error,
              conversionError == nil,
              let channel = output.floatChannelData?[0],
              output.frameLength > 0 else {
            return nil
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }

    // MARK: - Drain loop

    private func drain() {
        while true {
            stateLock.lock()
            if shutdownRequested {
                pendingSamples.removeAll(keepingCapacity: false)
                drainScheduled = false
                stateLock.unlock()
                releaseResources()
                return
            }

            if pendingSamples.isEmpty {
                drainScheduled = false
                stateLock.unlock()
                return
            }

            let samples = pendingSamples
            pendingSamples.removeAll(keepingCapacity: true)
            stateLock.unlock()

            guard ensureResourcesLoaded() else {
                clearPendingAndStopDraining()
                return
            }

            let finalized = processVAD(samples)
            if !finalized.isEmpty {
                for segment in finalized {
                    if let onSegment {
                        let samples = segment.samples
                        let pauseDetectedNs = segment.pauseDetectedNs
                        Task { @MainActor in
                            onSegment(samples, pauseDetectedNs)
                        }
                        continue
                    }
                    let transcribeStartNs = segment.pauseDetectedNs
                    if let text = transcribe(segment.samples) {
                        let readyNs = DispatchTime.now().uptimeNanoseconds
                        let audioSeconds = Double(segment.samples.count) / Double(Self.sampleRate)
                        let pauseToTranscriptMs = UtteranceTiming.elapsedMs(from: transcribeStartNs, to: readyNs)
                        let timing = UtteranceTiming(
                            audioSeconds: audioSeconds,
                            pauseToTranscriptMs: pauseToTranscriptMs,
                            transcriptReadyNs: readyNs
                        )
                        meetingTimingLogger.info(
                            "utterance audio=\(audioSeconds, format: .fixed(precision: 2))s pauseToTranscript=\(pauseToTranscriptMs, format: .fixed(precision: 0))ms chars=\(text.count)"
                        )
                        let handler = onFinal
                        Task { @MainActor in
                            handler(text, timing)
                        }
                    } else {
                        let readyNs = DispatchTime.now().uptimeNanoseconds
                        let audioSeconds = Double(segment.samples.count) / Double(Self.sampleRate)
                        let pauseToTranscriptMs = UtteranceTiming.elapsedMs(from: transcribeStartNs, to: readyNs)
                        meetingTimingLogger.info(
                            "utterance empty audio=\(audioSeconds, format: .fixed(precision: 2))s pauseToTranscript=\(pauseToTranscriptMs, format: .fixed(precision: 0))ms"
                        )
                    }
                }
            }
        }
    }

    private func clearPendingAndStopDraining() {
        stateLock.lock()
        acceptingInput = false
        pendingSamples.removeAll(keepingCapacity: false)
        drainScheduled = false
        stateLock.unlock()
    }

    // MARK: - Model loading

    private func ensureResourcesLoaded() -> Bool {
        if session != nil, vadContext != nil { return true }

        if !didInstallLogRedirect {
            didInstallLogRedirect = true
            // Suppress verbose Metal shader/debug spam; surface real errors.
            whisper_log_set({ level, text, _ in
                guard level == GGML_LOG_LEVEL_ERROR, let text else { return }
                fputs("[crispasr error] \(String(cString: text))", stderr)
            }, nil)
            // Feed free-form context prompts into Qwen3-ASR's system turn.
            setenv("CRISPASR_QWEN3_HOTWORDS_AS_CONTEXT", "1", 1)
        }

        let loadedSession = modelURL.path.withCString { path in
            crispasr_session_open(path, 4)
        }
        guard let loadedSession else {
            notifyError("Could not load the offline speech model.")
            return false
        }
        let prompt = initialPrompt
        if !prompt.isEmpty {
            _ = prompt.withCString { ptr in
                crispasr_session_set_hotwords(loadedSession, ptr, 1.0)
            }
        }

        var vadParams = whisper_vad_default_context_params()
        vadParams.use_gpu = false
        vadParams.n_threads = 1

        let loadedVAD = vadModelURL.path.withCString { path in
            whisper_vad_init_from_file_with_params(path, vadParams)
        }
        guard let loadedVAD else {
            crispasr_session_close(loadedSession)
            notifyError("Could not load the offline voice activity model.")
            return false
        }

        session = loadedSession
        vadContext = loadedVAD
        return true
    }

    private func releaseResources() {
        if let session {
            crispasr_session_close(session)
            self.session = nil
        }
        if let vadContext {
            whisper_vad_free(vadContext)
            self.vadContext = nil
        }
        vadRemainder.removeAll(keepingCapacity: false)
        preroll.removeAll(keepingCapacity: false)
        utterance.removeAll(keepingCapacity: false)
        utteranceProbs.removeAll(keepingCapacity: false)
        isSpeaking = false
        speechChunks = 0
        trailingSilenceChunks = 0
    }

    // MARK: - VAD segmentation

    private struct FinalizedUtterance {
        let samples: [Float]
        let pauseDetectedNs: UInt64
    }

    private func processVAD(_ newSamples: [Float]) -> [FinalizedUtterance] {
        guard let vadContext else { return [] }

        var input: [Float]
        if vadRemainder.isEmpty {
            input = newSamples
        } else {
            input = vadRemainder
            input.append(contentsOf: newSamples)
            vadRemainder.removeAll(keepingCapacity: true)
        }

        let window = Self.vadWindowSamples
        let usable = (input.count / window) * window
        guard usable > 0 else {
            vadRemainder = input
            return []
        }
        if usable < input.count {
            vadRemainder = Array(input[usable...])
        }

        let chunkCount = usable / window
        let probabilities: [Float] = input.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return [] }
            guard whisper_vad_detect_speech_continue(vadContext, base, Int32(usable)) else {
                return []
            }
            let count = Int(whisper_vad_n_probs(vadContext))
            guard let raw = whisper_vad_probs(vadContext) else { return [] }
            return Array(UnsafeBufferPointer(start: raw, count: count))
        }
        guard probabilities.count >= chunkCount else { return [] }

        var finalized: [FinalizedUtterance] = []

        for chunkIndex in 0..<chunkCount {
            let start = chunkIndex * window
            let chunk = Array(input[start..<start + window])
            let prob = probabilities[chunkIndex]
            let isSpeech = prob >= Self.speechThreshold

            if !isSpeaking {
                if isSpeech {
                    isSpeaking = true
                    utterance = preroll
                    utterance.append(contentsOf: chunk)
                    utteranceProbs = Array(repeating: 0, count: preroll.count / window)
                    utteranceProbs.append(prob)
                    preroll.removeAll(keepingCapacity: true)
                    speechChunks = 1
                    trailingSilenceChunks = 0
                } else {
                    preroll.append(contentsOf: chunk)
                    if preroll.count > Self.prerollSamples {
                        preroll.removeFirst(preroll.count - Self.prerollSamples)
                    }
                }
                continue
            }

            utterance.append(contentsOf: chunk)
            utteranceProbs.append(prob)
            if isSpeech {
                speechChunks += 1
                trailingSilenceChunks = 0
            } else {
                trailingSilenceChunks += 1
            }

            if trailingSilenceChunks >= Self.minSilenceChunks {
                if let trimmed = finalizeUtterance() {
                    finalized.append(FinalizedUtterance(
                        samples: trimmed,
                        pauseDetectedNs: DispatchTime.now().uptimeNanoseconds
                    ))
                }
                let keep = min(utterance.count, Self.prerollSamples)
                preroll = Array(utterance.suffix(keep))
                utterance.removeAll(keepingCapacity: true)
                utteranceProbs.removeAll(keepingCapacity: true)
                isSpeaking = false
                speechChunks = 0
                trailingSilenceChunks = 0
            } else if utterance.count >= Self.maxUtteranceSamples {
                // Split on the quietest recent chunk instead of slicing mid-word.
                if let split = splitLongUtterance() {
                    finalized.append(FinalizedUtterance(
                        samples: split.head,
                        pauseDetectedNs: DispatchTime.now().uptimeNanoseconds
                    ))
                    utterance = split.tail
                    utteranceProbs = split.tailProbs
                    speechChunks = utteranceProbs.filter { $0 >= Self.speechThreshold }.count
                    trailingSilenceChunks = 0
                    isSpeaking = !utterance.isEmpty
                }
            }
        }

        return finalized
    }

    private func finalizeUtterance() -> [Float]? {
        guard speechChunks >= Self.minSpeechChunks else { return nil }
        guard utterance.count >= Int(Double(Self.sampleRate) * 0.25) else { return nil }

        let excessSilenceChunks = max(0, trailingSilenceChunks - Self.speechPadChunks)
        let removeCount = excessSilenceChunks * Self.vadWindowSamples
        var samples = utterance
        if removeCount > 0, removeCount < samples.count {
            samples.removeLast(removeCount)
        }
        return samples
    }

    private func splitLongUtterance() -> (head: [Float], tail: [Float], tailProbs: [Float])? {
        guard speechChunks >= Self.minSpeechChunks else {
            utterance.removeAll(keepingCapacity: true)
            utteranceProbs.removeAll(keepingCapacity: true)
            isSpeaking = false
            speechChunks = 0
            trailingSilenceChunks = 0
            return nil
        }

        let window = Self.vadWindowSamples
        let totalChunks = utterance.count / window
        guard totalChunks > 4 else { return nil }

        let searchStart = max(1, totalChunks - Self.splitSearchTailChunks)
        var bestChunk = totalChunks - 1
        var bestProb: Float = .greatestFiniteMagnitude
        for idx in searchStart..<totalChunks where idx < utteranceProbs.count {
            if utteranceProbs[idx] < bestProb {
                bestProb = utteranceProbs[idx]
                bestChunk = idx
            }
        }

        let cutSample = min(utterance.count, (bestChunk + 1) * window)
        let head = Array(utterance[0..<cutSample])
        let overlapStart = max(0, cutSample - Self.prerollSamples)
        let tail = Array(utterance[overlapStart...])
        let tailStartChunk = overlapStart / window
        let tailProbs = tailStartChunk < utteranceProbs.count
            ? Array(utteranceProbs[tailStartChunk...])
            : []
        return (head, tail, tailProbs)
    }

    // MARK: - Qwen3-ASR transcription

    private func transcribe(_ samples: [Float]) -> String? {
        guard let session, !samples.isEmpty else { return nil }

        let language = languageCode
        let result: OpaquePointer? = samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return nil }
            return language.withCString { languagePtr in
                crispasr_session_transcribe_lang(session, base, Int32(buffer.count), languagePtr)
            }
        }

        guard let result else {
            notifyError("Offline transcription failed.")
            return nil
        }
        defer { crispasr_session_result_free(result) }

        let segmentCount = Int(crispasr_session_result_n_segments(result))
        var text = ""
        for index in 0..<segmentCount {
            if let raw = crispasr_session_result_segment_text(result, Int32(index)) {
                text += String(cString: raw)
            }
        }
        return sanitize(text)
    }

    private func sanitize(_ raw: String) -> String? {
        WhisperTextSanitizer.sanitize(raw)
    }

    private func notifyError(_ message: String) {
        let handler = onError
        Task { @MainActor in
            handler(message)
        }
    }
}
