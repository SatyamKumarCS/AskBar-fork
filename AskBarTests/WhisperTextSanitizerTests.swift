import Testing
@testable import AskBar

struct WhisperTextSanitizerTests {
    @Test func dropsPromptEchoesAndNoiseMarkers() {
        #expect(WhisperTextSanitizer.sanitize("Technical terms: SRAM, LangChain") == nil)
        #expect(WhisperTextSanitizer.sanitize("Hinglish in Roman script.") == nil)
        #expect(WhisperTextSanitizer.sanitize("hum SRAM cache use kar rahe hain") == nil)
        #expect(WhisperTextSanitizer.sanitize("[BLANK_AUDIO]") == nil)
        #expect(WhisperTextSanitizer.sanitize("(music)") == nil)
        #expect(WhisperTextSanitizer.sanitize("[Applause]") == nil)
        #expect(WhisperTextSanitizer.sanitize("♪ ♪") == nil)
    }

    @Test func collapsesRepetitionLoopsWhileKeepingNaturalSpeech() {
        #expect(WhisperTextSanitizer.sanitize("okay okay okay okay") == "okay")
        #expect(
            WhisperTextSanitizer.sanitize("we should check it we should check it we should check it")
            == "we should check it"
        )
        #expect(
            WhisperTextSanitizer.sanitize("That is a very very good question.")
            == "That is a very very good question."
        )
    }

    @Test func normalizesWhitespaceAndCapsLength() {
        #expect(WhisperTextSanitizer.sanitize("  hello   world\n  ") == "hello world")
        let long = String(repeating: "a", count: WhisperTextSanitizer.maxUtteranceChars + 50)
        #expect(WhisperTextSanitizer.sanitize(long)?.count == WhisperTextSanitizer.maxUtteranceChars)
    }

    @Test func keepsValidTechnicalAndHinglishText() {
        #expect(
            WhisperTextSanitizer.sanitize("We use LangChain and LangGraph on Kubernetes.")
            == "We use LangChain and LangGraph on Kubernetes."
        )
        #expect(
            WhisperTextSanitizer.sanitize("Thank you for joining the call.")
            == "Thank you for joining the call."
        )
    }

    @Test func computesMonotonicElapsedMsSafely() {
        #expect(UtteranceTiming.elapsedMs(from: 1_000_000_000, to: 1_250_000_000) == 250.0)
        #expect(UtteranceTiming.elapsedMs(from: 2_000_000_000, to: 1_000_000_000) == 0.0)
    }
}
