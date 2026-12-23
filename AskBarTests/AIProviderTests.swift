import Testing
import Foundation
@testable import AskBar

@Suite(.serialized)
@MainActor
struct AIProviderTests {
    @Test func everyProviderHasASelectableDefault() {
        #expect(AIProvider.allCases.count == 7)
        for provider in AIProvider.allCases {
            #expect(!provider.defaultModel.isEmpty)
            #expect(provider.availableModels.contains(provider.defaultModel),
                    "\(provider.displayName) default \(provider.defaultModel) must be in its picker")
            #expect(provider.apiKeyDefaultsKey.hasPrefix("apiKey_"))
            #expect(provider.selectedModelDefaultsKey.hasPrefix("selectedModel_"))
        }
    }

    @Test func visionModelsAreSelectableCatalogEntries() {
        for provider in AIProvider.allCases {
            #expect(provider.visionModels.isSubset(of: Set(provider.availableModels)),
                    "\(provider.displayName) lists a vision model that is not in its picker")
        }
        #expect(AIProvider.claude.supportsImages("claude-sonnet-5-5"))
        #expect(!AIProvider.groq.supportsImages("openai/gpt-oss-120b"))
        #expect(AIProvider.groq.supportsImages("qwen/qwen3.8-27b"))
    }

    @Test func selectedModelFallsBackForUnknownStoredValue() {
        let provider = AIProvider.openai
        let key = provider.selectedModelDefaultsKey
        let original = UserDefaults.standard.string(forKey: key)
        defer { restore(original, forKey: key) }

        UserDefaults.standard.set("retired-model-id", forKey: key)
        #expect(provider.selectedModel == provider.defaultModel)
    }

    @Test func selectedModelUsesSelectableStoredValue() {
        let provider = AIProvider.gemini
        let key = provider.selectedModelDefaultsKey
        let original = UserDefaults.standard.string(forKey: key)
        defer { restore(original, forKey: key) }

        let model = provider.availableModels[1]
        UserDefaults.standard.set(model, forKey: key)
        #expect(provider.selectedModel == model)
    }

    @Test func preferredProviderAutoSelectsFirstConfiguredKey() throws {
        let suiteName = "AskBarProviderTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(AIProvider.claude.rawValue, forKey: AIProvider.selectedProviderDefaultsKey)
        let resolved = AIProvider.syncSelectedProvider(defaults: defaults) { provider in
            provider == .groq ? "gsk_test" : nil
        }
        #expect(resolved == .groq)
        #expect(defaults.string(forKey: AIProvider.selectedProviderDefaultsKey) == AIProvider.groq.rawValue)

        // Keeps the stored provider when it also has a key.
        let kept = AIProvider.syncSelectedProvider(defaults: defaults) { provider in
            (provider == .groq || provider == .gemini) ? "key" : nil
        }
        #expect(kept == .groq)
    }

    private func restore(_ value: String?, forKey key: String) {
        if let value {
            UserDefaults.standard.set(value, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}
