//
//  AccurateTranscriber.swift
//  AskBar
//
//  Optional alternative engine for Meeting Mode. The offline pipeline
//  (ScreenCaptureKit → Silero VAD) still finds where each utterance ends;
//  with this engine selected, every finished VAD segment is transcribed by
//  Whisper instead of Qwen3-ASR:
//
//    1. Groq (cloud, whisper-large-v3) — fastest and most accurate, free tier
//    2. WhisperKit (on-device, large-v3-turbo) — free, private, offline
//    3. The bundled Qwen3-ASR result — last resort, so the transcript never stalls
//
//  Both Whisper engines get a technical-vocabulary prompt, which is what fixes
//  "SRAM and DRAM" being heard as "SM and DM".
//

import Foundation
import Combine
import OSLog
@preconcurrency import WhisperKit

private let accurateTimingLogger = Logger(subsystem: "com.aryankinha.AskBar", category: "timing")

// MARK: - Engine choice

enum MeetingTranscriptionEngine: String, CaseIterable, Identifiable {
    /// Bundled Qwen3-ASR: offline, no setup (default).
    case offline
    /// Groq whisper-large-v3, then on-device WhisperKit, then Qwen3-ASR.
    case whisper

    var id: String { rawValue }

    static let defaultsKey = "meetingTranscriptionEngine"

    static var current: MeetingTranscriptionEngine {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let engine = MeetingTranscriptionEngine(rawValue: raw) else {
            return .offline
        }
        return engine
    }

    var displayName: String {
        switch self {
        case .offline: return "Offline (built-in)"
        case .whisper: return "Groq → WhisperKit"
        }
    }

    /// Shown in Settings → Meeting while capturing.
    var statusName: String {
        switch self {
        case .offline: return "Qwen3-ASR (offline)"
        case .whisper: return "Groq → WhisperKit (Qwen3-ASR fallback)"
        }
    }
}

// MARK: - Coordinator

@MainActor
final class AccurateTranscriber: ObservableObject {
    static let shared = AccurateTranscriber()

    /// Which engine produced the most recent utterance (shown in Settings).
    @Published private(set) var lastEngineUsed: String = ""
    /// Last Groq problem, if any (invalid key, rate limit, network error).
    @Published private(set) var groqStatus: String = ""

    private var groqCooldownUntil: Date = .distantPast

    /// Transcribes one VAD segment (16 kHz mono). Tries Groq, then WhisperKit,
    /// and finally `fallback` (the offline Qwen3-ASR result for the same
    /// audio). Returns nil only when every engine produced nothing usable.
    func transcribe(samples: [Float],
                    language: String,
                    prompt: String,
                    localPrompt: String,
                    fallback: () async -> String?) async -> String? {
        let startNs = DispatchTime.now().uptimeNanoseconds

        if let speech = AudioTrim.trimSilence(samples) {
            if let key = GroqTranscriber.apiKey, Date() >= groqCooldownUntil {
                do {
                    let raw = try await GroqTranscriber.transcribe(
                        samples: speech, apiKey: key, language: language, prompt: prompt)
                    groqStatus = ""
                    if let clean = Self.accept(raw, prompt: prompt) {
                        finish("Groq Whisper", startNs: startNs, samples: samples)
                        return clean
                    }
                } catch GroqError.unauthorized {
                    groqStatus = "Groq rejected the API key — check it in Settings."
                    groqCooldownUntil = Date().addingTimeInterval(300)
                } catch GroqError.rateLimited(let retryAfter) {
                    groqStatus = "Groq free-tier limit reached — using the fallback for \(Int(retryAfter)) s."
                    groqCooldownUntil = Date().addingTimeInterval(retryAfter)
                } catch {
                    groqStatus = "Groq error: \(error.localizedDescription)"
                }
            }

            if let raw = await WhisperKitManager.shared.transcribe(
                    samples: speech, language: language, prompt: localPrompt),
               let clean = Self.accept(raw, prompt: localPrompt) {
                finish("WhisperKit (on-device)", startNs: startNs, samples: samples)
                return clean
            }
        }

        let offline = await fallback()
        finish("Qwen3-ASR (offline fallback)", startNs: startNs, samples: samples)
        return offline
    }

    private func finish(_ engine: String, startNs: UInt64, samples: [Float]) {
        lastEngineUsed = engine
        let ms = UtteranceTiming.elapsedMs(from: startNs, to: DispatchTime.now().uptimeNanoseconds)
        let audioSeconds = Double(samples.count) / 16_000
        accurateTimingLogger.info(
            "accurate engine=\(engine, privacy: .public) audio=\(audioSeconds, format: .fixed(precision: 2))s ms=\(ms, format: .fixed(precision: 0))"
        )
    }

    /// Whisper's known failure modes on unclear audio: empty output, stock
    /// phrases learned from YouTube captions, or echoing the prompt back.
    /// Accepted text then goes through the same sanitizer as Qwen3-ASR text.
    static func accept(_ raw: String, prompt: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let normalized = text.lowercased()
            .trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        let hallucinations: Set<String> = [
            "thank you", "thanks for watching", "thank you for watching",
            "you", "bye", "okay", "subtitles by the amara.org community"
        ]
        if hallucinations.contains(normalized) { return nil }
        if normalized.count > 12, prompt.lowercased().contains(normalized) { return nil }
        return WhisperTextSanitizer.sanitize(text)
    }
}

// MARK: - Groq (cloud Whisper)

enum GroqError: Error {
    case unauthorized
    case rateLimited(TimeInterval)
    case http(Int, String)
    case badResponse
}

enum GroqTranscriber {
    /// Keychain account for a Groq key used only for transcription.
    static let apiKeyAccount = "groqTranscriptionApiKey"
    /// Full large-v3: Groq's most accurate Whisper model.
    static let model = "whisper-large-v3"
    static let endpoint = URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!

    /// The transcription key from Settings → Meeting if one is set (and
    /// valid); otherwise the Groq chat-provider key, so one key covers both.
    static var apiKey: String? {
        if let own = APIKeyStore.key(account: apiKeyAccount) {
            return looksValid(own) ? own : nil
        }
        if let provider = APIKeyStore.key(for: .groq), looksValid(provider) {
            return provider
        }
        return nil
    }

    /// Groq keys are a single token starting with "gsk_". Rejects pasted
    /// text (spaces / line breaks) so it isn't sent as an Authorization header.
    static func looksValid(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("gsk_")
            && trimmed.count >= 20 && trimmed.count <= 200
            && trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    }

    static func transcribe(samples: [Float], apiKey: String, language: String, prompt: String) async throws -> String {
        let boundary = "AskBar-\(UUID().uuidString)"
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        // Don't hold up the answer for long: on timeout we fall back.
        request.timeoutInterval = 8
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        func appendField(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        appendField("model", model)
        appendField("language", language)
        appendField("prompt", prompt)
        appendField("temperature", "0")
        appendField("response_format", "json")
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"utterance.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(WAVEncoder.encode(samples: samples, sampleRate: 16_000))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        let (data, response) = try await URLSession.shared.upload(for: request, from: body)
        let http = response as? HTTPURLResponse
        switch http?.statusCode ?? 0 {
        case 200:
            struct Result: Decodable { let text: String }
            guard let result = try? JSONDecoder().decode(Result.self, from: data) else {
                throw GroqError.badResponse
            }
            return result.text
        case 401, 403:
            throw GroqError.unauthorized
        case 429:
            let retry = http?.value(forHTTPHeaderField: "retry-after").flatMap(TimeInterval.init) ?? 60
            throw GroqError.rateLimited(max(5, min(retry, 600)))
        default:
            throw GroqError.http(http?.statusCode ?? 0, String(decoding: data.prefix(300), as: UTF8.self))
        }
    }
}

// MARK: - WhisperKit (on-device Whisper)

@MainActor
final class WhisperKitManager: ObservableObject {
    static let shared = WhisperKitManager()

    enum State: Equatable {
        case notDownloaded
        case downloading(Double)
        case downloaded
        case loading
        case ready
        case failed(String)
    }

    /// large-v3-turbo, quantized — WhisperKit's default for Apple Silicon Macs.
    /// Multilingual, so Hindi / Hinglish questions still work.
    static let modelVariant = "openai_whisper-large-v3-v20240930_626MB"
    static let approximateSize = "≈ 630 MB"

    @Published private(set) var state: State

    private var pipe: WhisperKit?
    private var loadTask: Task<WhisperKit?, Never>?
    private static let folderDefaultsKey = "whisperKitModelFolder"

    /// Model and tokenizer live in Application Support, never ~/Documents.
    static var downloadBase: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("AskBar/WhisperKit", isDirectory: true)
    }

    /// Folder of the downloaded model, if it is still on disk.
    private static var modelFolder: URL? {
        guard let path = UserDefaults.standard.string(forKey: folderDefaultsKey),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    private init() {
        state = Self.modelFolder == nil ? .notDownloaded : .downloaded
    }

    var isDownloaded: Bool { Self.modelFolder != nil }

    /// Downloads the model (once) and loads it.
    func download() {
        if case .downloading = state { return }
        state = .downloading(0)
        Task {
            do {
                let folder = try await WhisperKit.download(
                    variant: Self.modelVariant,
                    downloadBase: Self.downloadBase,
                    progressCallback: { progress in
                        let fraction = progress.fractionCompleted
                        Task { @MainActor in
                            WhisperKitManager.shared.state = .downloading(fraction)
                        }
                    }
                )
                UserDefaults.standard.set(folder.path, forKey: Self.folderDefaultsKey)
                state = .downloaded
                _ = await load()
            } catch {
                state = .failed("Download failed: \(error.localizedDescription)")
            }
        }
    }

    /// Loads the model in the background if it is downloaded. Called when
    /// Meeting Mode starts so the first question doesn't wait for loading.
    func prepareIfDownloaded() {
        guard isDownloaded, pipe == nil, loadTask == nil else { return }
        Task { _ = await load() }
    }

    private func load() async -> WhisperKit? {
        if let pipe { return pipe }
        if let loadTask { return await loadTask.value }
        guard let folder = Self.modelFolder else {
            state = .notDownloaded
            return nil
        }
        state = .loading
        let task = Task<WhisperKit?, Never> {
            let config = WhisperKitConfig(
                modelFolder: folder.path,
                // Keep the tokenizer next to the model (the default is
                // ~/Documents/huggingface, which triggers a Documents prompt).
                tokenizerFolder: WhisperKitManager.downloadBase,
                verbose: false,
                logLevel: .error,
                prewarm: true,
                load: true,
                download: false
            )
            return try? await WhisperKit(config)
        }
        loadTask = task
        let loaded = await task.value
        loadTask = nil
        pipe = loaded
        state = loaded == nil ? .failed("Couldn't load the model — try downloading it again.") : .ready
        return loaded
    }

    /// Returns nil (so the caller falls back) if the model isn't ready yet;
    /// in that case loading is started for the next utterance.
    func transcribe(samples: [Float], language: String, prompt: String) async -> String? {
        guard let pipe else {
            prepareIfDownloaded()
            return nil
        }
        var options = DecodingOptions(
            task: .transcribe,
            language: language,
            temperature: 0,
            usePrefillPrompt: true,
            detectLanguage: false,
            skipSpecialTokens: true,
            withoutTimestamps: true
        )
        if let tokenizer = pipe.tokenizer {
            options.promptTokens = tokenizer.encode(text: " " + prompt)
                .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        }
        do {
            let results = try await pipe.transcribe(audioArray: samples, decodeOptions: options)
            return results.map(\.text).joined(separator: " ")
        } catch {
            return nil
        }
    }
}

// MARK: - Audio helpers

enum AudioTrim {
    /// Cuts leading/trailing silence. Returns nil if there is less than
    /// ~0.3 s of speech, which Whisper tends to hallucinate on.
    static func trimSilence(_ samples: [Float], sampleRate: Int = 16_000) -> [Float]? {
        guard !samples.isEmpty else { return nil }
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        let threshold = max(Float(0.004), peak * 0.08)
        let frame = sampleRate / 50   // 20 ms
        var first: Int?
        var last: Int?
        var index = 0
        while index < samples.count {
            let end = min(index + frame, samples.count)
            var framePeak: Float = 0
            for i in index..<end { framePeak = max(framePeak, abs(samples[i])) }
            if framePeak > threshold {
                if first == nil { first = index }
                last = end
            }
            index = end
        }
        guard let first, let last else { return nil }
        let pad = sampleRate / 4
        let start = max(0, first - pad)
        let stop = min(samples.count, last + pad)
        guard stop - start >= sampleRate * 3 / 10 else { return nil }
        return Array(samples[start..<stop])
    }
}

enum WAVEncoder {
    /// 16-bit PCM mono WAV, built in memory.
    static func encode(samples: [Float], sampleRate: Int) -> Data {
        var pcm = Data(capacity: samples.count * 2)
        for sample in samples {
            let clamped = max(-1, min(1, sample))
            var value = Int16(clamped * Float(Int16.max)).littleEndian
            withUnsafeBytes(of: &value) { pcm.append(contentsOf: $0) }
        }
        var header = Data()
        func append32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { header.append(contentsOf: $0) } }
        func append16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { header.append(contentsOf: $0) } }
        header.append(Data("RIFF".utf8)); append32(UInt32(36 + pcm.count))
        header.append(Data("WAVE".utf8))
        header.append(Data("fmt ".utf8)); append32(16); append16(1); append16(1)
        append32(UInt32(sampleRate)); append32(UInt32(sampleRate * 2)); append16(2); append16(16)
        header.append(Data("data".utf8)); append32(UInt32(pcm.count))
        return header + pcm
    }
}
