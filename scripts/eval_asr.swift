import Foundation
import AVFoundation
import crispasr

// Local evaluation CLI running WAV clips through the same CrispASR + Silero VAD
// path as AskBar's Meeting Mode.
//
// Build & run via: scripts/eval_asr.sh --manifest clips.tsv [options]

struct Config {
    var modelPath = "AskBar/Models/qwen3-asr-0.6b-q4_k.gguf"
    var vadPath = "AskBar/Models/ggml-silero-v6.2.0.bin"
    var language = "en"
    var hotwords = ""
    var hotwordsSet = false
    var useVAD = true
    var threads = 4
    var manifestPath: String?
    var singleWav: String?
    var singleRef = ""
    var maxUtteranceSeconds = 25.0
    var minSilenceChunks = 20
    var speechThreshold: Float = 0.42
}

struct Clip {
    let path: String
    let reference: String
}

func printUsage() {
    fputs("""
    Usage: eval_asr [--manifest clips.tsv | --wav clip.wav [--ref "text"]]
                    [--model path.gguf] [--vad path.bin]
                    [--lang en|auto|hi|...] [--hotwords "text"]
                    [--no-vad] [--threads N]
                    [--max-utterance-s 25] [--min-silence-chunks 20]
                    [--speech-threshold 0.42]

    Manifest format (TSV, '#' comments ignored):
      /path/to/clip.wav<TAB>reference transcript

    """, stderr)
}

func parseArgs() -> Config {
    var cfg = Config()
    let args = Array(CommandLine.arguments.dropFirst())
    var i = 0
    while i < args.count {
        let flag = args[i]
        func nextValue() -> String {
            guard i + 1 < args.count else {
                fputs("Missing value for \(flag)\n", stderr)
                exit(2)
            }
            i += 1
            return args[i]
        }
        switch flag {
        case "--model": cfg.modelPath = nextValue()
        case "--vad": cfg.vadPath = nextValue()
        case "--lang": cfg.language = nextValue()
        case "--hotwords":
            cfg.hotwords = nextValue()
            cfg.hotwordsSet = true
        case "--no-vad": cfg.useVAD = false
        case "--threads": cfg.threads = Int(nextValue()) ?? 4
        case "--manifest": cfg.manifestPath = nextValue()
        case "--wav": cfg.singleWav = nextValue()
        case "--ref": cfg.singleRef = nextValue()
        case "--max-utterance-s": cfg.maxUtteranceSeconds = Double(nextValue()) ?? 25.0
        case "--min-silence-chunks": cfg.minSilenceChunks = Int(nextValue()) ?? 20
        case "--speech-threshold": cfg.speechThreshold = Float(nextValue()) ?? 0.42
        case "-h", "--help":
            printUsage()
            exit(0)
        default:
            fputs("Unknown argument: \(flag)\n", stderr)
            printUsage()
            exit(2)
        }
        i += 1
    }
    return cfg
}

func loadClips(cfg: Config) -> [Clip] {
    if let wav = cfg.singleWav {
        return [Clip(path: wav, reference: cfg.singleRef)]
    }
    guard let manifestPath = cfg.manifestPath else {
        fputs("Provide --manifest or --wav.\n", stderr)
        printUsage()
        exit(2)
    }
    let content = try! String(contentsOfFile: manifestPath, encoding: .utf8)
    let baseDir = URL(fileURLWithPath: manifestPath).deletingLastPathComponent()
    var clips: [Clip] = []
    for rawLine in content.split(whereSeparator: \.isNewline) {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("#") { continue }
        let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
        let rawPath = String(parts[0]).trimmingCharacters(in: .whitespaces)
        let ref = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
        let path = rawPath.hasPrefix("/") ? rawPath : baseDir.appendingPathComponent(rawPath).path
        clips.append(Clip(path: path, reference: ref))
    }
    return clips
}

func loadPCM16kMono(_ path: String) throws -> [Float] {
    let url = URL(fileURLWithPath: path)
    let file = try AVAudioFile(forReading: url)
    let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    let srcFormat = file.processingFormat
    let frameCount = AVAudioFrameCount(file.length)
    guard let src = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: frameCount) else {
        return []
    }
    try file.read(into: src)
    if srcFormat == target, let ch = src.floatChannelData?[0] {
        return Array(UnsafeBufferPointer(start: ch, count: Int(src.frameLength)))
    }
    guard let conv = AVAudioConverter(from: srcFormat, to: target) else { return [] }
    let ratio = 16_000.0 / srcFormat.sampleRate
    let cap = AVAudioFrameCount(Double(src.frameLength) * ratio + 1024)
    guard let dst = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return [] }
    var fed = false
    var err: NSError?
    conv.convert(to: dst, error: &err) { _, status in
        if fed {
            status.pointee = .endOfStream
            return nil
        }
        fed = true
        status.pointee = .haveData
        return src
    }
    guard err == nil, let ch = dst.floatChannelData?[0], dst.frameLength > 0 else { return [] }
    return Array(UnsafeBufferPointer(start: ch, count: Int(dst.frameLength)))
}

func segmentWithSileroVAD(_ all: [Float], vadContext: OpaquePointer, cfg: Config) -> [[Float]] {
    let sampleRate = 16_000
    let window = 512
    let prerollSamples = window * 10
    let minSpeechChunks = 4
    let speechPadChunks = 6
    let maxUtteranceSamples = Int(Double(sampleRate) * cfg.maxUtteranceSeconds)
    let splitSearchTailChunks = 94

    var segments: [[Float]] = []
    var preroll: [Float] = []
    var utterance: [Float] = []
    var utteranceProbs: [Float] = []
    var isSpeaking = false
    var speechChunks = 0
    var trailingSilenceChunks = 0

    func finalize() -> [Float]? {
        guard speechChunks >= minSpeechChunks, utterance.count >= sampleRate / 4 else { return nil }
        let excess = max(0, trailingSilenceChunks - speechPadChunks)
        let remove = excess * window
        var out = utterance
        if remove > 0, remove < out.count { out.removeLast(remove) }
        return out
    }

    // Score the entire clip in one streaming-equivalent pass with trailing silence flush.
    let pad = [Float](repeating: 0, count: window * (cfg.minSilenceChunks + 2))
    let stream = all + pad
    let usable = (stream.count / window) * window
    let chunkCount = usable / window
    guard chunkCount > 0 else { return [] }

    let probs: [Float] = stream.withUnsafeBufferPointer { buf in
        guard let base = buf.baseAddress else { return [] }
        guard whisper_vad_detect_speech(vadContext, base, Int32(usable)) else { return [] }
        let n = Int(whisper_vad_n_probs(vadContext))
        guard let raw = whisper_vad_probs(vadContext) else { return [] }
        return Array(UnsafeBufferPointer(start: raw, count: n))
    }
    guard probs.count >= chunkCount else { return [] }

    for idx in 0..<chunkCount {
        let start = idx * window
        let chunk = Array(stream[start..<start + window])
        let prob = probs[idx]
        let isSpeech = prob >= cfg.speechThreshold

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
                if preroll.count > prerollSamples {
                    preroll.removeFirst(preroll.count - prerollSamples)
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

        if trailingSilenceChunks >= cfg.minSilenceChunks {
            if let s = finalize() { segments.append(s) }
            let keep = min(utterance.count, prerollSamples)
            preroll = Array(utterance.suffix(keep))
            utterance.removeAll(keepingCapacity: true)
            utteranceProbs.removeAll(keepingCapacity: true)
            isSpeaking = false
            speechChunks = 0
            trailingSilenceChunks = 0
        } else if utterance.count >= maxUtteranceSamples {
            let totalChunks = utterance.count / window
            let searchStart = max(1, totalChunks - splitSearchTailChunks)
            var bestChunk = totalChunks - 1
            var bestProb: Float = .greatestFiniteMagnitude
            for j in searchStart..<totalChunks where j < utteranceProbs.count {
                if utteranceProbs[j] < bestProb {
                    bestProb = utteranceProbs[j]
                    bestChunk = j
                }
            }
            let cut = min(utterance.count, (bestChunk + 1) * window)
            if speechChunks >= minSpeechChunks {
                segments.append(Array(utterance[0..<cut]))
            }
            let overlapStart = max(0, cut - prerollSamples)
            utterance = Array(utterance[overlapStart...])
            let tailStart = overlapStart / window
            utteranceProbs = tailStart < utteranceProbs.count ? Array(utteranceProbs[tailStart...]) : []
            speechChunks = utteranceProbs.filter { $0 >= cfg.speechThreshold }.count
            trailingSilenceChunks = 0
            isSpeaking = !utterance.isEmpty
        }
    }
    return segments
}

func transcribeSegment(session: OpaquePointer, samples: [Float], lang: String) -> String {
    let result: OpaquePointer? = samples.withUnsafeBufferPointer { buf in
        guard let base = buf.baseAddress else { return nil }
        return lang.withCString { lp in
            crispasr_session_transcribe_lang(session, base, Int32(buf.count), lp)
        }
    }
    guard let result else { return "" }
    defer { crispasr_session_result_free(result) }
    var text = ""
    let n = crispasr_session_result_n_segments(result)
    for i in 0..<n {
        if let raw = crispasr_session_result_segment_text(result, i) {
            text += String(cString: raw)
        }
    }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
}

let cfg = parseArgs()
let clips = loadClips(cfg: cfg)

whisper_log_set({ level, text, _ in
    guard level == GGML_LOG_LEVEL_ERROR, let text else { return }
    fputs("[crispasr error] \(String(cString: text))", stderr)
}, nil)
setenv("CRISPASR_QWEN3_HOTWORDS_AS_CONTEXT", "1", 1)

guard let session = cfg.modelPath.withCString({ crispasr_session_open($0, Int32(cfg.threads)) }) else {
    fputs("Failed to load model: \(cfg.modelPath)\n", stderr)
    exit(1)
}
defer { crispasr_session_close(session) }

if cfg.hotwordsSet || !cfg.hotwords.isEmpty {
    _ = cfg.hotwords.withCString { crispasr_session_set_hotwords(session, $0, 1.0) }
}

var vadContext: OpaquePointer?
if cfg.useVAD {
    var vp = whisper_vad_default_context_params()
    vp.use_gpu = false
    vp.n_threads = 1
    vadContext = cfg.vadPath.withCString { whisper_vad_init_from_file_with_params($0, vp) }
    guard vadContext != nil else {
        fputs("Failed to load VAD model: \(cfg.vadPath)\n", stderr)
        exit(1)
    }
}
defer { if let vadContext { whisper_vad_free(vadContext) } }

print("model=\(URL(fileURLWithPath: cfg.modelPath).lastPathComponent) lang=\(cfg.language) vad=\(cfg.useVAD) hotwords=\(cfg.hotwords.isEmpty ? "<empty>" : cfg.hotwords)")
print("---")

var totalAudio = 0.0
var totalInfer = 0.0
var emptyCount = 0

for clip in clips {
    do {
        let pcm = try loadPCM16kMono(clip.path)
        let audioSec = Double(pcm.count) / 16_000.0
        let segments: [[Float]]
        if let vadContext {
            segments = segmentWithSileroVAD(pcm, vadContext: vadContext, cfg: cfg)
        } else {
            segments = pcm.isEmpty ? [] : [pcm]
        }

        let t0 = DispatchTime.now().uptimeNanoseconds
        var parts: [String] = []
        for seg in segments {
            let text = transcribeSegment(session: session, samples: seg, lang: cfg.language)
            if !text.isEmpty { parts.append(text) }
        }
        let inferSec = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000_000.0
        let output = parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)

        totalAudio += audioSec
        totalInfer += inferSec
        if output.isEmpty { emptyCount += 1 }

        let name = URL(fileURLWithPath: clip.path).lastPathComponent
        print(String(format: "[%@] audio=%.2fs time=%.2fs segs=%d empty=%@", name, audioSec, inferSec, segments.count, output.isEmpty ? "YES" : "NO"))
        print("  REF: \(clip.reference)")
        print("  OUT: \(output)")
    } catch {
        print("[\(clip.path)] ERROR: \(error.localizedDescription)")
        emptyCount += 1
    }
}

let rtf = totalAudio > 0 ? totalInfer / totalAudio : 0
print("---")
print(String(format: "SUMMARY clips=%d empty=%d audio=%.2fs infer=%.2fs rtf=%.2f", clips.count, emptyCount, totalAudio, totalInfer, rtf))
