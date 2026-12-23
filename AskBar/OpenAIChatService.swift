//
//  OpenAIChatService.swift
//  AskBar
//
//  Generic OpenAI-compatible chat completion streaming used by OpenAI, Groq,
//  OpenRouter, NVIDIA and DeepSeek.
//

import Foundation

struct OpenAICompatibleService {
    let endpoint: URL
    let apiKey: String
    let model: String
    let providerName: String
    let extraHeaders: [String: String]
    /// Provider-specific request fields (e.g. reasoning effort).
    var extraBody: [String: Any] = [:]

    func stream(prompt: String, systemPrompt: String, imageJPEG: Data? = nil) async throws -> AsyncThrowingStream<String, Error> {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = AIServiceFactory.requestTimeout
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in extraHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }

        var userContent: Any = prompt
        if let imageJPEG, !imageJPEG.isEmpty {
            userContent = [
                ["type": "text", "text": prompt],
                ["type": "image_url",
                 "image_url": ["url": "data:image/jpeg;base64,\(imageJPEG.base64EncodedString())"]]
            ]
        }

        var body: [String: Any] = [
            "model": model,
            "stream": true,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userContent]
            ]
        ]
        body.merge(extraBody) { _, new in new }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (lineStream, _) = try await AIServiceFactory.session.streamLines(for: req)

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await line in lineStream {
                        if let text = try StreamParser.openAIText(from: line, provider: providerName) {
                            continuation.yield(text)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

struct OpenAIService: AIServiceProtocol {
    func send(prompt: String, systemPrompt: String) async throws -> AsyncThrowingStream<String, Error> {
        try await send(prompt: prompt, systemPrompt: systemPrompt, imageJPEG: nil)
    }

    func send(prompt: String, systemPrompt: String, imageJPEG: Data?) async throws -> AsyncThrowingStream<String, Error> {
        guard let key = AIServiceFactory.apiKey(for: .openai) else {
            throw AIServiceError.missingAPIKey(provider: "OpenAI")
        }
        guard let url = URL(string: "https://api.openai.com/v1/chat/completions") else {
            throw AIServiceError.invalidResponse
        }
        let svc = OpenAICompatibleService(endpoint: url, apiKey: key,
                                          model: AIProvider.openai.selectedModel,
                                          providerName: "OpenAI",
                                          extraHeaders: [:])
        return try await svc.stream(prompt: prompt, systemPrompt: systemPrompt, imageJPEG: imageJPEG)
    }
}

struct GroqService: AIServiceProtocol {
    func send(prompt: String, systemPrompt: String) async throws -> AsyncThrowingStream<String, Error> {
        try await send(prompt: prompt, systemPrompt: systemPrompt, imageJPEG: nil)
    }

    /// Live replies: low reasoning effort keeps the first word fast.
    func send(prompt: String, systemPrompt: String, imageJPEG: Data?) async throws -> AsyncThrowingStream<String, Error> {
        try await stream(prompt: prompt, systemPrompt: systemPrompt, imageJPEG: imageJPEG, reasoningEffort: "low")
    }

    /// Coding / MCQ problems on screen reason at medium effort.
    func solveScreen(prompt: String, systemPrompt: String, imageJPEG: Data?) async throws -> AsyncThrowingStream<String, Error> {
        try await stream(prompt: prompt, systemPrompt: systemPrompt, imageJPEG: imageJPEG, reasoningEffort: "medium")
    }

    /// gpt-oss models "think" before answering; the reasoning text is never
    /// shown, so it is not streamed back. Other Groq models get no extra fields.
    static func extraBody(model: String, reasoningEffort: String) -> [String: Any] {
        guard model.hasPrefix("openai/gpt-oss") else { return [:] }
        return ["reasoning_effort": reasoningEffort, "include_reasoning": false]
    }

    private func stream(prompt: String, systemPrompt: String, imageJPEG: Data?,
                        reasoningEffort: String) async throws -> AsyncThrowingStream<String, Error> {
        guard let key = AIServiceFactory.apiKey(for: .groq) else {
            throw AIServiceError.missingAPIKey(provider: "Groq")
        }
        guard let url = URL(string: "https://api.groq.com/openai/v1/chat/completions") else {
            throw AIServiceError.invalidResponse
        }
        let model = AIProvider.groq.selectedModel
        let svc = OpenAICompatibleService(endpoint: url, apiKey: key,
                                          model: model,
                                          providerName: "Groq",
                                          extraHeaders: [:],
                                          extraBody: Self.extraBody(model: model, reasoningEffort: reasoningEffort))
        return try await svc.stream(prompt: prompt, systemPrompt: systemPrompt, imageJPEG: imageJPEG)
    }
}

struct OpenRouterService: AIServiceProtocol {
    func send(prompt: String, systemPrompt: String) async throws -> AsyncThrowingStream<String, Error> {
        try await send(prompt: prompt, systemPrompt: systemPrompt, imageJPEG: nil)
    }

    func send(prompt: String, systemPrompt: String, imageJPEG: Data?) async throws -> AsyncThrowingStream<String, Error> {
        guard let key = AIServiceFactory.apiKey(for: .openrouter) else {
            throw AIServiceError.missingAPIKey(provider: "OpenRouter")
        }
        guard let url = URL(string: "https://openrouter.ai/api/v1/chat/completions") else {
            throw AIServiceError.invalidResponse
        }
        let svc = OpenAICompatibleService(endpoint: url, apiKey: key,
                                          model: AIProvider.openrouter.selectedModel,
                                          providerName: "OpenRouter",
                                          extraHeaders: [
                                            "HTTP-Referer": "https://askbar.app",
                                            "X-Title": "AskBar"
                                          ])
        return try await svc.stream(prompt: prompt, systemPrompt: systemPrompt, imageJPEG: imageJPEG)
    }
}

/// DeepSeek: OpenAI-compatible Chat Completions at api.deepseek.com.
/// Thinking mode is on by default (slow): it is disabled for live replies and
/// kept at low effort for problems on screen, where correctness matters more.
struct DeepSeekService: AIServiceProtocol {
    static let liveReplyBody: [String: Any] = ["thinking": ["type": "disabled"]]
    static let solveScreenBody: [String: Any] = ["reasoning_effort": "low"]

    func send(prompt: String, systemPrompt: String) async throws -> AsyncThrowingStream<String, Error> {
        try await send(prompt: prompt, systemPrompt: systemPrompt, imageJPEG: nil)
    }

    func send(prompt: String, systemPrompt: String, imageJPEG: Data?) async throws -> AsyncThrowingStream<String, Error> {
        try await stream(prompt: prompt, systemPrompt: systemPrompt, imageJPEG: imageJPEG, extraBody: Self.liveReplyBody)
    }

    func solveScreen(prompt: String, systemPrompt: String, imageJPEG: Data?) async throws -> AsyncThrowingStream<String, Error> {
        try await stream(prompt: prompt, systemPrompt: systemPrompt, imageJPEG: imageJPEG, extraBody: Self.solveScreenBody)
    }

    private func stream(prompt: String, systemPrompt: String, imageJPEG: Data?,
                        extraBody: [String: Any]) async throws -> AsyncThrowingStream<String, Error> {
        guard let key = AIServiceFactory.apiKey(for: .deepseek) else {
            throw AIServiceError.missingAPIKey(provider: "DeepSeek")
        }
        guard let url = URL(string: "https://api.deepseek.com/chat/completions") else {
            throw AIServiceError.invalidResponse
        }
        let svc = OpenAICompatibleService(endpoint: url, apiKey: key,
                                          model: AIProvider.deepseek.selectedModel,
                                          providerName: "DeepSeek",
                                          extraHeaders: [:],
                                          extraBody: extraBody)
        return try await svc.stream(prompt: prompt, systemPrompt: systemPrompt, imageJPEG: imageJPEG)
    }
}
