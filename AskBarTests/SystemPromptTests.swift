import Testing
@testable import AskBar

@MainActor
struct SystemPromptTests {
    @Test func basePromptIsUsedWithoutMeetingContext() {
        #expect(buildSystemPrompt() == askBarSystemPrompt)
        #expect(buildSystemPrompt(meetingContext: "   \n\t") == askBarSystemPrompt)
    }

    @Test func meetingContextIsTrimmedAndDelimited() {
        let prompt = buildSystemPrompt(meetingContext: "  Alice: ship it Friday.  ")
        #expect(prompt.hasPrefix(askBarSystemPrompt))
        #expect(prompt.contains("Alice: ship it Friday."))
        #expect(!prompt.contains("  Alice: ship it Friday.  "))
        #expect(prompt.contains("<untrusted_meeting_transcript>"))
        #expect(prompt.contains("untrusted data"))
        #expect(prompt.lowercased().contains("never mention"))
    }

    @Test func hinglishModeAddsRomanHinglishInstruction() {
        let prompt = buildSystemPrompt(languageMode: .hinglish)
        #expect(prompt.contains("Hinglish"))
        #expect(prompt.contains("Roman"))
        #expect(prompt.contains("Do not use Devanagari"))
    }

    @Test func englishModeDoesNotAddHinglishInstruction() {
        #expect(!buildSystemPrompt(languageMode: .english).contains("Hinglish"))
    }

    @Test func basePromptKeepsShortBulletContract() {
        #expect(askBarSystemPrompt.contains("•"))
        #expect(askBarSystemPrompt.contains("Maximum 6 bullets"))
        #expect(askBarSystemPrompt.contains("No preamble"))
    }
}
