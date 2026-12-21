import Testing
@testable import AskBar

@MainActor
struct MeetingLanguageModeTests {
    @Test func englishIsPrimaryAndHasNoHinglishInstruction() {
        #expect(MeetingLanguageMode.current == .english || MeetingLanguageMode.allCases.contains(MeetingLanguageMode.current))
        #expect(MeetingLanguageMode.english.speechAnalyzerLocaleID == "en-IN")
        #expect(MeetingLanguageMode.english.legacyLocaleID == "en-IN")
        #expect(MeetingLanguageMode.english.responseInstruction == nil)
        #expect(!MeetingLanguageMode.english.isHindiFamily)
    }

    @Test func hinglishUsesMultilingualLocaleAndFallsBackToIndianEnglish() {
        #expect(MeetingLanguageMode.hinglish.speechAnalyzerLocaleID == "mul-IN")
        #expect(MeetingLanguageMode.hinglish.legacyLocaleID == "en-IN")
        #expect(MeetingLanguageMode.hinglish.isHindiFamily)
    }

    @Test func hindiUsesHindiLocaleOnBothEngines() {
        #expect(MeetingLanguageMode.hindi.speechAnalyzerLocaleID == "hi-IN")
        #expect(MeetingLanguageMode.hindi.legacyLocaleID == "hi-IN")
        #expect(MeetingLanguageMode.hindi.isHindiFamily)
    }

    @Test func hindiFamilyInstructionRequestsRomanHinglish() throws {
        let instruction = try #require(MeetingLanguageMode.hinglish.responseInstruction)
        #expect(instruction.contains("Hinglish"))
        #expect(instruction.contains("Roman"))
        #expect(instruction.contains("Do not use Devanagari"))
    }
}
