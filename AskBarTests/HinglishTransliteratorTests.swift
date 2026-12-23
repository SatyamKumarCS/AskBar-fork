import Testing
@testable import AskBar

@MainActor
struct HinglishTransliteratorTests {
    @Test func romanizesEverydayHinglish() {
        #expect(HinglishTransliterator.romanize("अब रिलोकेट कर लोगे") == "ab riloket kar loge")
        #expect(HinglishTransliterator.romanize("कहते") == "kahte")
        #expect(HinglishTransliterator.romanize("करना") == "karna")
        #expect(HinglishTransliterator.romanize("मित्र") == "mitra")
    }

    @Test func keepsLatinTechTermsAndPunctuation() {
        #expect(HinglishTransliterator.romanize("SRAM और DRAM में क्या difference है?")
                == "SRAM aur DRAM mein kya difference hai?")
        #expect(HinglishTransliterator.romanize("What is a deadlock?") == "What is a deadlock?")
        #expect(!HinglishTransliterator.containsDevanagari("ab riloket kar loge"))
        #expect(HinglishTransliterator.containsDevanagari("क्या"))
    }

    @Test func onlyHinglishModeRomanizesTranscripts() {
        let devanagari = "क्या आप relocate करेंगे?"
        #expect(!HinglishTransliterator.containsDevanagari(MeetingLanguageMode.hinglish.displayTranscript(devanagari)))
        #expect(MeetingLanguageMode.hindi.displayTranscript(devanagari) == devanagari)
        #expect(MeetingLanguageMode.english.displayTranscript("Hello there") == "Hello there")
    }
}
