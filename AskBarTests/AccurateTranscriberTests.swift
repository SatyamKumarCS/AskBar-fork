import Testing
import Foundation
@testable import AskBar

@MainActor
struct AccurateTranscriberTests {
    @Test func offlineEngineIsTheDefault() {
        #expect(MeetingTranscriptionEngine(rawValue: "unknown") == nil)
        #expect(MeetingTranscriptionEngine.offline.displayName == "Offline (built-in)")
        #expect(MeetingTranscriptionEngine.whisper.displayName == "Groq → WhisperKit")
    }

    @Test func whisperLanguageFollowsMeetingLanguage() {
        #expect(MeetingLanguageMode.english.alternativeWhisperLanguageCode == "en")
        #expect(MeetingLanguageMode.hinglish.alternativeWhisperLanguageCode == "hi")
        #expect(MeetingLanguageMode.hindi.alternativeWhisperLanguageCode == "hi")
    }

    @Test func groqKeyValidation() {
        #expect(GroqTranscriber.looksValid("gsk_" + String(repeating: "a", count: 40)))
        #expect(GroqTranscriber.looksValid("  gsk_" + String(repeating: "b", count: 40) + "\n"))
        #expect(!GroqTranscriber.looksValid("sk-" + String(repeating: "a", count: 40)))
        #expect(!GroqTranscriber.looksValid("gsk_short"))
        #expect(!GroqTranscriber.looksValid("gsk_" + String(repeating: "a", count: 20) + " pasted text"))
    }

    @Test func rejectsWhisperHallucinationsAndPromptEchoes() {
        let prompt = "Technical interview question about SRAM, DRAM, cache."
        #expect(AccurateTranscriber.accept("Thank you.", prompt: prompt) == nil)
        #expect(AccurateTranscriber.accept("   ", prompt: prompt) == nil)
        #expect(AccurateTranscriber.accept("question about SRAM, DRAM", prompt: prompt) == nil)
        #expect(AccurateTranscriber.accept(" What is the difference between SRAM and DRAM? ", prompt: prompt)
                == "What is the difference between SRAM and DRAM?")
    }

    @Test func trimSilenceDropsSilenceAndPadsSpeech() {
        #expect(AudioTrim.trimSilence([]) == nil)
        #expect(AudioTrim.trimSilence([Float](repeating: 0, count: 16_000)) == nil)
        // A blip shorter than 0.3 s with no room for padding is dropped.
        var blip = [Float](repeating: 0, count: 3_200)
        for i in 1_000..<1_200 { blip[i] = 0.5 }
        #expect(AudioTrim.trimSilence(blip) == nil)
        // 1 s of tone between 1 s of silence on each side is trimmed with padding.
        var speech = [Float](repeating: 0, count: 48_000)
        for i in 16_000..<32_000 { speech[i] = 0.5 }
        let trimmed = AudioTrim.trimSilence(speech)
        #expect(trimmed?.count == 16_000 + 2 * 4_000)
    }

    @Test func wavHeaderDescribes16BitMonoPCM() {
        let wav = WAVEncoder.encode(samples: [0, 0.5, -0.5, 1], sampleRate: 16_000)
        #expect(wav.count == 44 + 8)
        #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
        #expect(String(decoding: wav[8..<12], as: UTF8.self) == "WAVE")
        let sampleRate = wav[24..<28].enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
        #expect(sampleRate == 16_000)
    }
}
