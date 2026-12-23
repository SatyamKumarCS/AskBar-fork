//
//  OpenAIChatService.swift
//  AskBar
//
//  Generic OpenAI-compatible chat completion streaming used by OpenAI, Groq, OpenRouter.
//

import Foundation

struct OpenAICompatibleService {
    let endpoint: URL
    let apiKey: String
    let model: String
    let providerName: String
    let extraHeaders: [String: String]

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

        let body: [String: Any] = [
            "model": model,
            "stream": true,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userContent]
            ]
        ]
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

    func send(prompt: String, systemPrompt: String, imageJPEG: Data?) async throws -> AsyncThrowingStream<String, Error> {
        guard let key = AIServiceFactory.apiKey(for: .groq) else {
            throw AIServiceError.missingAPIKey(provider: "Groq")
        }
        guard let url = URL(string: "https://api.groq.com/openai/v1/chat/completions") else {
            throw AIServiceError.invalidResponse
        }
        let svc = OpenAICompatibleService(endpoint: url, apiKey: key,
                                          model: AIProvider.groq.selectedModel,
                                          providerName: "Groq",
                                          extraHeaders: [:])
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
