//
//  SpeechAnalyzerTranscriber.swift
//  AskBar
//
//  macOS 26+ meeting transcription backed by Apple's SpeechAnalyzer.
//  The session owns one SpeechTranscriber, consumes its volatile/final
//  results, and forwards audio buffers supplied by ScreenCaptureKit.
//

import Foundation
import AVFoundation
import CoreMedia
import Speech

@available(macOS 26.0, *)
final class SpeechAnalyzerMeetingSession: @unchecked Sendable {
    typealias TextHandler = @MainActor @Sendable (String) -> Void
    typealias ErrorHandler = @MainActor @Sendable (Error) async -> Void
    typealias SpeechEndHandler = TextHandler

    private let transcriber: SpeechTranscriber
    private let analyzer: SpeechAnalyzer
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let targetFormat: AVAudioFormat
    private var converter: AVAudioConverter?

    private var startTask: Task<Void, Never>?
    private var resultTask: Task<Void, Never>?
    private var detectorTask: Task<Void, Never>?
    private var isShutdown = false

    private let lock = NSLock()
    private var finalizedRanges: Set<String> = []
    private var latestVolatileRangeKey: String?
    private var latestVolatileText: String?

    private let onPartial: TextHandler
    private let onFinal: TextHandler
    private let onSpeechEnd: SpeechEndHandler
    private let onError: ErrorHandler

    /// Resolve and install the SpeechAnalyzer asset for a locale if needed.
    /// Also returns the audio format the analyzer expects; live buffers must be
    /// converted to it because `AnalyzerInput(buffer:)` traps otherwise.
    static func prepare(localeID: String) async throws -> (locale: Locale, format: AVAudioFormat) {
        guard SpeechTranscriber.isAvailable else {
            throw SpeechAnalyzerSessionError.notAvailable
        }
        guard let locale = await SpeechTranscriber.supportedLocale(
            equivalentTo: Locale(identifier: localeID)
        ) else {
            throw SpeechAnalyzerSessionError.unsupportedLocale(localeID)
        }

        let probe = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        let status = await AssetInventory.status(forModules: [probe])
        if status != .installed {
            let installedIDs = await SpeechTranscriber.installedLocales.map {
                $0.identifier.replacingOccurrences(of: "-", with: "_")
            }
            let normalized = locale.identifier.replacingOccurrences(of: "-", with: "_")
            if !installedIDs.contains(normalized) {
                guard let request = try await AssetInventory.assetInstallationRequest(
                    supporting: [probe]
                ) else {
                    throw SpeechAnalyzerSessionError.assetUnavailable(localeID)
                }
                try await request.downloadAndInstall()
            }
        }

        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [probe, SpeechDetector()]
        ) else {
            throw SpeechAnalyzerSessionError.assetUnavailable(localeID)
        }
        return (locale, format)
    }

    init(locale: Locale,
         format: AVAudioFormat,
         onPartial: @escaping TextHandler,
         onFinal: @escaping TextHandler,
         onSpeechEnd: @escaping SpeechEndHandler,
         onError: @escaping ErrorHandler) {
        self.targetFormat = format
        self.onPartial = onPartial
        self.onFinal = onFinal
        self.onSpeechEnd = onSpeechEnd
        self.onError = onError

        let transcriber = SpeechTranscriber(
            locale: locale,
            preset: .timeIndexedProgressiveTranscription
        )
        self.transcriber = transcriber

        let detector = SpeechDetector()
        let analyzer = SpeechAnalyzer(modules: [transcriber, detector])
        self.analyzer = analyzer

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(
            of: AnalyzerInput.self,
            bufferingPolicy: .unbounded
        )
        self.continuation = continuation

        resultTask = Task { [weak self] in
            guard let self else { return }
            do {
                for try await result in transcriber.results {
                    if Task.isCancelled { break }
                    let text = String(result.text.characters)
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }

                    let key = "\(result.range.start.seconds)-\(result.range.duration.seconds)"
                    if result.isFinal {
                        let isNew = lock.withLock { self.finalizedRanges.insert(key).inserted }
                        guard isNew else { continue }
                        lock.withLock {
                            self.latestVolatileText = nil
                            self.latestVolatileRangeKey = nil
                        }
                        await onFinal(trimmed)
                    } else {
                        lock.withLock {
                            self.latestVolatileRangeKey = key
                            self.latestVolatileText = trimmed
                        }
                        await onPartial(trimmed)
                    }
                }
            } catch {
                if !Task.isCancelled {
                    await onError(error)
                }
            }
        }

        detectorTask = Task { [weak self] in
            guard let self else { return }
            do {
                var wasSpeaking = false
                for try await result in detector.results {
                    if Task.isCancelled { break }
                    if result.speechDetected {
                        wasSpeaking = true
                    } else if wasSpeaking {
                        wasSpeaking = false
                        let ended: (key: String, text: String)? = lock.withLock {
                            guard let key = self.latestVolatileRangeKey,
                                  let text = self.latestVolatileText,
                                  !self.finalizedRanges.contains(key) else { return nil }
                            _ = self.finalizedRanges.insert(key)
                            self.latestVolatileRangeKey = nil
                            self.latestVolatileText = nil
                            return (key, text)
                        }
                        if let ended {
                            await onSpeechEnd(ended.text)
                        }
                    }
                }
            } catch {
                if !Task.isCancelled {
                    await onError(error)
                }
            }
        }

        startTask = Task {
            do {
                try await analyzer.start(inputSequence: stream)
            } catch {
                if !Task.isCancelled {
                    await onError(error)
                }
            }
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard let converted = convertedBuffer(buffer) else { return }
        continuation.yield(AnalyzerInput(buffer: converted))
    }

    private func convertedBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if buffer.format == targetFormat { return buffer }

        lock.lock()
        defer { lock.unlock() }

        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: targetFormat)
        }
        guard let converter else { return nil }

        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 1024)
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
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
        guard status != .error, conversionError == nil, output.frameLength > 0 else { return nil }
        return output
    }

    func shutdown() async {
        guard !isShutdown else { return }
        isShutdown = true
        continuation.finish()
        await analyzer.cancelAndFinishNow()
        startTask?.cancel()
        resultTask?.cancel()
        detectorTask?.cancel()
        startTask = nil
        resultTask = nil
        detectorTask = nil
    }
}

enum SpeechAnalyzerSessionError: LocalizedError {
    case notAvailable
    case unsupportedLocale(String)
    case assetUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .notAvailable:
            return "SpeechAnalyzer is not available on this Mac."
        case .unsupportedLocale(let localeID):
            return "SpeechAnalyzer locale \(localeID) is not supported."
        case .assetUnavailable(let localeID):
            return "SpeechAnalyzer asset for \(localeID) is unavailable."
        }
    }
}
