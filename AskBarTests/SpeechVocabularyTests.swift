import Testing
@testable import AskBar

@MainActor
struct SpeechVocabularyTests {
    @Test func dictationHintsStayWithinApplesLimit() {
        let terms = SpeechVocabulary.technicalTerms
        #expect(terms.count <= 100)
        #expect(Set(terms).count == terms.count)
    }

    @Test func offlinePromptTermsAreAlsoDictationHints() {
        for term in SpeechVocabulary.offlinePromptTerms {
            #expect(SpeechVocabulary.technicalTerms.contains(term))
        }
        #expect(SpeechVocabulary.offlinePromptTerms.contains("DRAM"))
    }

    @Test func whisperPromptsCarryTheKeyTerms() {
        #expect(SpeechVocabulary.whisperPrompt.contains("SRAM, DRAM"))
        #expect(SpeechVocabulary.whisperPrompt.count <= 421)
        #expect(SpeechVocabulary.whisperKitPrompt.contains("SRAM, DRAM"))
    }
}
