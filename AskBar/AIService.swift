//
//  AIService.swift
//  AskBar
//

import Foundation

enum AIServiceError: LocalizedError {
    case missingAPIKey(provider: String)
    case invalidResponse
    case httpError(status: Int, body: String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey(let p): return "Missing API key for \(p). Open Settings to add one."
        case .invalidResponse: return "Invalid response from server."
        case .httpError(let status, let body): return "HTTP \(status): \(body)"
        }
    }
}

protocol AIServiceProtocol {
    func send(prompt: String, systemPrompt: String) async throws -> AsyncThrowingStream<String, Error>

    /// Same as `send(prompt:systemPrompt:)`, with an optional JPEG attached to
    /// the user turn. Callers pass an image only when
    /// `AIProvider.selectedModelSupportsImages` is true; the image lives only
    /// in this one request.
    func send(prompt: String, systemPrompt: String, imageJPEG: Data?) async throws -> AsyncThrowingStream<String, Error>

    /// "Solve the screen" request. Same as `send(prompt:systemPrompt:imageJPEG:)`
    /// unless a provider tunes reasoning for it: coding and MCQ problems need
    /// correctness more than a fast first word.
    func solveScreen(prompt: String, systemPrompt: String, imageJPEG: Data?) async throws -> AsyncThrowingStream<String, Error>
}

extension AIServiceProtocol {
    func send(prompt: String, systemPrompt: String, imageJPEG: Data?) async throws -> AsyncThrowingStream<String, Error> {
        try await send(prompt: prompt, systemPrompt: systemPrompt)
    }

    func solveScreen(prompt: String, systemPrompt: String, imageJPEG: Data?) async throws -> AsyncThrowingStream<String, Error> {
        try await send(prompt: prompt, systemPrompt: systemPrompt, imageJPEG: imageJPEG)
    }

    func send(prompt: String) async throws -> AsyncThrowingStream<String, Error> {
        try await send(prompt: prompt, systemPrompt: askBarSystemPrompt)
    }
}

enum AIServiceFactory {
    /// Long enough for reasoning models to emit a first token, short enough
    /// that a dead connection does not hang the bar forever.
    /// Long enough for reasoning models to emit a first token, short enough
    /// that a dead connection does not hang the bar forever.
    static let requestTimeout: TimeInterval = 120

    /// Shared session tuned for low-latency SSE streaming across consecutive
    /// meeting turns (keeps TLS/HTTP-2 connections warm).
    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = requestTimeout
        config.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: config)
    }()

    static func make(for provider: AIProvider) -> AIServiceProtocol {
        switch provider {
        case .claude: return ClaudeService()
        case .openai: return OpenAIService()
        case .groq: return GroqService()
        case .gemini: return GeminiService()
        case .openrouter: return OpenRouterService()
        case .nvidia: return NvidiaService()
        case .deepseek: return DeepSeekService()
        }
    }

    static func endpoint(for provider: AIProvider) -> URL? {
        switch provider {
        case .claude: return URL(string: "https://api.anthropic.com/v1/messages")
        case .openai: return URL(string: "https://api.openai.com/v1/chat/completions")
        case .groq: return URL(string: "https://api.groq.com/openai/v1/chat/completions")
        case .gemini: return URL(string: "https://generativelanguage.googleapis.com/v1beta/models")
        case .openrouter: return URL(string: "https://openrouter.ai/api/v1/chat/completions")
        case .nvidia: return URL(string: "https://integrate.api.nvidia.com/v1/chat/completions")
        case .deepseek: return URL(string: "https://api.deepseek.com/chat/completions")
        }
    }

    /// Opens (or refreshes) the TLS connection to the provider on the shared
    /// streaming session so the real request can reuse it. Fire this before
    /// work that precedes the request (screen capture + OCR) to hide the
    /// handshake. Sends no API key and no content: just a HEAD to the host.
    static func prewarmConnection(for provider: AIProvider) {
        guard let url = endpoint(for: provider) else { return }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "HEAD"
        session.dataTask(with: request) { _, _, _ in }.resume()
    }

    static func apiKey(for provider: AIProvider) -> String? {
        APIKeyStore.key(for: provider)
    }

    /// Verify a provider key and selected model with one tiny request. Used by
    /// the per-provider "Test connection" button in Settings before the user
    /// relies on the key in a real meeting.
    static func testConnection(for provider: AIProvider) async throws {
        guard apiKey(for: provider) != nil else {
            throw AIServiceError.missingAPIKey(provider: provider.displayName)
        }
        let service = make(for: provider)
        let stream = try await service.send(
            prompt: "Reply with the single word OK.",
            systemPrompt: "Reply with exactly the single word OK."
        )
        for try await chunk in stream {
            if !chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return
            }
        }
        throw AIServiceError.invalidResponse
    }
}

/// Retrying rate-limited (429) requests. Providers usually say how long to
/// wait (Groq's free tier: "Please try again in 1.13s"), typically a second or
/// two, so a short wait beats showing an error mid-interview.
enum RateLimitRetry {
    static let maxAttempts = 3
    /// Never wait longer than this; a longer hint means a real quota error.
    static let maxWait: TimeInterval = 20

    /// Seconds to wait before retry number `attempt` (0-based): the provider's
    /// hint when there is one, otherwise exponential backoff (0.5 s, 1 s, 2 s).
    /// Nil means "don't retry".
    static func delay(retryAfterHeader: String?, body: String, attempt: Int) -> TimeInterval? {
        guard attempt < maxAttempts else { return nil }
        let wait = hint(retryAfterHeader: retryAfterHeader, body: body)
            ?? 0.5 * pow(2, Double(attempt))
        return wait <= maxWait ? wait : nil
    }

    /// The `retry-after` header, or "try again in 1.13s" / "in 850ms" from
    /// the error body.
    static func hint(retryAfterHeader: String?, body: String) -> TimeInterval? {
        if let header = retryAfterHeader?.trimmingCharacters(in: .whitespaces),
           let seconds = TimeInterval(header) {
            return seconds
        }
        let patterns = [#"try again in ([0-9.]+)ms"#, #"try again in ([0-9.]+)s"#]
        for (index, pattern) in patterns.enumerated() {
            guard let range = body.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else {
                continue
            }
            let number = String(body[range])
                .components(separatedBy: CharacterSet(charactersIn: "0123456789.").inverted)
                .first { !$0.isEmpty }
                .flatMap(TimeInterval.init)
            if let number { return index == 0 ? number / 1000 : number }
        }
        return nil
    }
}

// Helper: read a streamed HTTP body as lines
extension URLSession {
    func streamLines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) {
        var (bytes, response) = try await self.bytes(for: request)
        var attempt = 0
        while let http = response as? HTTPURLResponse, http.statusCode == 429 {
            let body = await drainBody(bytes)
            guard let wait = RateLimitRetry.delay(
                retryAfterHeader: http.value(forHTTPHeaderField: "retry-after"),
                body: body,
                attempt: attempt
            ) else {
                throw AIServiceError.httpError(status: 429, body: body)
            }
            attempt += 1
            try await Task.sleep(nanoseconds: UInt64((wait + 0.25) * 1_000_000_000))
            (bytes, response) = try await self.bytes(for: request)
        }
        guard let http = response as? HTTPURLResponse else {
            throw AIServiceError.invalidResponse
        }
        if !(200..<300).contains(http.statusCode) {
            let body = await drainBody(bytes)
            throw AIServiceError.httpError(status: http.statusCode, body: body)
        }

        // A 2xx response that is not SSE is normally a JSON error body from a
        // gateway or a provider rejecting the request. Surface it instead of
        // silently presenting an empty answer.
        let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if !contentType.isEmpty && !contentType.contains("text/event-stream") {
            let body = await drainBody(bytes)
            throw AIServiceError.httpError(
                status: http.statusCode,
                body: body.isEmpty ? "Unexpected response from server." : body
            )
        }

        let stream = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do {
                    for try await line in bytes.lines {
                        continuation.yield(line)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (stream, http)
    }

    /// Drain at most ~500 characters of an error body for the user-visible
    /// message. Reading line-by-line avoids unbounded HTML/JSON dumps.
    private func drainBody(_ bytes: URLSession.AsyncBytes) async -> String {
        var body = ""
        do {
            for try await line in bytes.lines {
                body += line + "\n"
                if body.count >= 500 { break }
            }
        } catch {
            // The HTTP status is still the useful part of the error.
        }
        return String(body.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
    }
}
