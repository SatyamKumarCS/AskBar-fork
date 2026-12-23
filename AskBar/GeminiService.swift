//
//  GeminiService.swift
//  AskBar
//

import Foundation

struct GeminiService: AIServiceProtocol {
    func send(prompt: String, systemPrompt: String) async throws -> AsyncThrowingStream<String, Error> {
        try await send(prompt: prompt, systemPrompt: systemPrompt, imageJPEG: nil)
    }

    func send(prompt: String, systemPrompt: String, imageJPEG: Data?) async throws -> AsyncThrowingStream<String, Error> {
        guard let key = AIServiceFactory.apiKey(for: .gemini) else {
            throw AIServiceError.missingAPIKey(provider: "Gemini")
        }
        let model = AIProvider.gemini.selectedModel
        let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        // Use SSE-style streaming. The key goes in a header (not the URL) so
        // it cannot leak through proxy logs or error metadata.
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(encodedModel):streamGenerateContent?alt=sse") else {
            throw AIServiceError.invalidResponse
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = AIServiceFactory.requestTimeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "x-goog-api-key")

        var parts: [[String: Any]] = []
        if let imageJPEG, !imageJPEG.isEmpty {
            parts.append(["inline_data": ["mime_type": "image/jpeg",
                                          "data": imageJPEG.base64EncodedString()]])
        }
        parts.append(["text": prompt])

        let body: [String: Any] = [
            "systemInstruction": [
                "parts": [["text": systemPrompt]]
            ],
            "contents": [
                ["parts": parts]
            ]
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (lineStream, _) = try await AIServiceFactory.session.streamLines(for: req)

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await line in lineStream {
                        if let text = try StreamParser.geminiText(from: line) {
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
