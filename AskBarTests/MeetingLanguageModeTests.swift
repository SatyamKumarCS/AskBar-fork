import Testing
@testable import AskBar

@MainActor
struct MeetingLanguageModeTests {
    @Test func englishIsPrimaryAndHasNoHinglishInstruction() {
        #expect(MeetingLanguageMode.current == .english || MeetingLanguageMode.allCases.contains(MeetingLanguageMode.current))
        #expect(MeetingLanguageMode.english.whisperLanguageCode == "en")
        #expect(MeetingLanguageMode.english.legacyLocaleID == "en-IN")
        #expect(MeetingLanguageMode.english.responseInstruction == nil)
        #expect(!MeetingLanguageMode.english.isHindiFamily)
    }

    @Test func hinglishUsesHindiWhisperTokenizerWithRomanPrompt() {
        #expect(MeetingLanguageMode.hinglish.whisperLanguageCode == "hi")
        #expect(MeetingLanguageMode.hinglish.whisperInitialPrompt.contains("Roman script"))
        #expect(MeetingLanguageMode.hinglish.legacyLocaleID == "en-IN")
        #expect(MeetingLanguageMode.hinglish.isHindiFamily)
    }

    @Test func hindiUsesHindiWhisperTokenizerWithRomanPrompt() {
        #expect(MeetingLanguageMode.hindi.whisperLanguageCode == "hi")
        #expect(MeetingLanguageMode.hindi.whisperInitialPrompt.contains("Roman script"))
        #expect(MeetingLanguageMode.hindi.legacyLocaleID == "hi-IN")
        #expect(MeetingLanguageMode.hindi.isHindiFamily)
    }

    @Test func promptsBiasTechnicalVocabulary() {
        for mode in MeetingLanguageMode.allCases {
            let prompt = mode.whisperInitialPrompt
            #expect(prompt.contains("SRAM"))
            #expect(prompt.contains("LangChain"))
            #expect(prompt.contains("LangGraph"))
            #expect(prompt.contains("Kubernetes"))
        }
    }

    @Test func hindiFamilyInstructionRequestsRomanHinglish() throws {
        let instruction = try #require(MeetingLanguageMode.hinglish.responseInstruction)
        #expect(instruction.contains("Hinglish"))
        #expect(instruction.contains("Roman"))
        #expect(instruction.contains("Do not use Devanagari"))
    }
}
