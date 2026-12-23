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
}

extension AIServiceProtocol {
    func send(prompt: String, systemPrompt: String, imageJPEG: Data?) async throws -> AsyncThrowingStream<String, Error> {
        try await send(prompt: prompt, systemPrompt: systemPrompt)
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
        }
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

// Helper: read a streamed HTTP body as lines
extension URLSession {
    func streamLines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, HTTPURLResponse) {
        let (bytes, response) = try await self.bytes(for: request)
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
