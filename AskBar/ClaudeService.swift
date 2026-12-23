//
//  ClaudeService.swift
//  AskBar
//

import Foundation

struct ClaudeService: AIServiceProtocol {
    func send(prompt: String, systemPrompt: String) async throws -> AsyncThrowingStream<String, Error> {
        try await send(prompt: prompt, systemPrompt: systemPrompt, imageJPEG: nil)
    }

    func send(prompt: String, systemPrompt: String, imageJPEG: Data?) async throws -> AsyncThrowingStream<String, Error> {
        guard let key = AIServiceFactory.apiKey(for: .claude) else {
            throw AIServiceError.missingAPIKey(provider: "Claude")
        }
        guard let url = URL(string: "https://api.anthropic.com/v1/messages") else {
            throw AIServiceError.invalidResponse
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = AIServiceFactory.requestTimeout
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")

        var content: Any = prompt
        if let imageJPEG, !imageJPEG.isEmpty {
            content = [
                ["type": "image",
                 "source": ["type": "base64",
                            "media_type": "image/jpeg",
                            "data": imageJPEG.base64EncodedString()]],
                ["type": "text", "text": prompt]
            ]
        }

        let body: [String: Any] = [
            "model": AIProvider.claude.selectedModel,
            "max_tokens": 2048,
            "stream": true,
            "system": systemPrompt,
            "messages": [["role": "user", "content": content]]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (lineStream, _) = try await AIServiceFactory.session.streamLines(for: req)

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await line in lineStream {
                        if let text = try StreamParser.claudeText(from: line) {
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
