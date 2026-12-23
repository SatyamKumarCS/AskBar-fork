//
//  AIProvider.swift
//  AskBar
//

import Foundation

enum AIProvider: String, CaseIterable, Identifiable, Codable {
    case claude
    case openai
    case groq
    case gemini
    case openrouter
    case nvidia
    case deepseek

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .openai: return "ChatGPT"
        case .groq: return "Groq"
        case .gemini: return "Gemini"
        case .openrouter: return "OpenRouter"
        case .nvidia: return "NVIDIA"
        case .deepseek: return "DeepSeek"
        }
    }

    var iconName: String {
        switch self {
        case .claude: return "sparkles"
        case .openai: return "bubble.left.and.bubble.right.fill"
        case .groq: return "bolt.fill"
        case .gemini: return "diamond.fill"
        case .openrouter: return "arrow.triangle.branch"
        case .nvidia: return "cpu"
        case .deepseek: return "fish.fill"
        }
    }

    // Model IDs below were verified against the providers' public catalogs on
    // 2026-12-11. They still change regularly: validate any stored selection
    // against this list, and refresh the catalogs before a release.
    var defaultModel: String {
        switch self {
        case .claude: return "claude-opus-5-5"
        case .openai: return "gpt-6.2-sol"
        case .groq: return "openai/gpt-oss-120b"
        case .gemini: return "gemini-4-hydrogen"
        case .openrouter: return "meta-llama/llama-3.3-70b-instruct"
        case .nvidia: return "nvidia/nemotron-3.5-lightning-30b-a3b"
        case .deepseek: return "deepseek-flash"
        }
    }

    var availableModels: [String] {
        switch self {
        case .claude:
            return ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"]
        case .openai:
            return ["gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.1-terra", "gpt-6-luna"]
        case .groq:
            return ["openai/gpt-oss-120b", "openai/gpt-oss-20b", "qwen/qwen3.8-27b"]
        case .gemini:
            return ["gemini-4-carbon", "gemini-4-neon", "gemini-4-hydrogen"]
        case .openrouter:
            return ["meta-llama/llama-3.3-70b-instruct", "google/gemma-3-27b-it",
                    "google/gemini-4-neon", "openai/gpt-6.2-astra"]
        case .nvidia:
            return ["nvidia/nemotron-3.5-lightning-30b-a3b", "nvidia/nemotron-3-ultra-550b-a55b",
                    "mistralai/mistral-large-4-1t-a52b", "moonshotai/kimi-k3.1-pro"]
        case .deepseek:
            // Flash (V4.1) is fast and reads images; V4 Pro is stronger, text only.
            return ["deepseek-flash", "deepseek-v4-pro"]
        }
    }

    /// Models in `availableModels` that accept an image next to the text.
    /// "Solve the screen" attaches the screenshot only for these; every other
    /// model gets the on-device OCR text alone.
    var visionModels: Set<String> {
        switch self {
        case .claude, .openai, .gemini:
            return Set(availableModels)
        case .groq:
            return ["qwen/qwen3.8-27b"]
        case .openrouter:
            return ["google/gemma-3-27b-it", "google/gemini-4-neon", "openai/gpt-6.2-astra"]
        case .nvidia:
            return []
        case .deepseek:
            return ["deepseek-flash"]
        }
    }

    func supportsImages(_ model: String) -> Bool {
        visionModels.contains(model)
    }

    var selectedModelSupportsImages: Bool {
        supportsImages(selectedModel)
    }

    var apiKeyDefaultsKey: String {
        "apiKey_\(rawValue)"
    }

    var selectedModelDefaultsKey: String {
        "selectedModel_\(rawValue)"
    }

    /// Currently chosen model for this provider, persisted in `UserDefaults`.
    /// Falls back to `defaultModel` when nothing is stored or when the stored
    /// model has been removed from the catalog (avoiding silent 404s).
    var selectedModel: String {
        if let stored = UserDefaults.standard.string(forKey: selectedModelDefaultsKey),
           availableModels.contains(stored) {
            return stored
        }
        return defaultModel
    }

    static let selectedProviderDefaultsKey = "selectedProvider"

    /// Returns the stored provider if it has a saved API key; otherwise falls
    /// back to the first provider with a saved key so users never have to
    /// switch manually after entering a single key.
    static func preferredProvider(
        defaults: UserDefaults = .standard,
        keyLookup: (AIProvider) -> String? = { APIKeyStore.key(for: $0) }
    ) -> AIProvider {
        let stored = defaults.string(forKey: selectedProviderDefaultsKey)
            .flatMap(AIProvider.init(rawValue:))
        if let stored, keyLookup(stored) != nil {
            return stored
        }
        if let firstConfigured = AIProvider.allCases.first(where: { keyLookup($0) != nil }) {
            return firstConfigured
        }
        return stored ?? .claude
    }

    @discardableResult
    static func syncSelectedProvider(
        defaults: UserDefaults = .standard,
        keyLookup: (AIProvider) -> String? = { APIKeyStore.key(for: $0) }
    ) -> AIProvider {
        let chosen = preferredProvider(defaults: defaults, keyLookup: keyLookup)
        if defaults.string(forKey: selectedProviderDefaultsKey) != chosen.rawValue {
            defaults.set(chosen.rawValue, forKey: selectedProviderDefaultsKey)
        }
        return chosen
    }
}
