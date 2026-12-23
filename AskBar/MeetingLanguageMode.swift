//
//  MeetingLanguageMode.swift
//  AskBar
//
//  The remote-speaker transcription language for Meeting Mode. English is the
//  primary language; Hinglish and Hindi are the secondary modes. Meeting audio
//  is transcribed offline by the bundled Whisper model, and the same mode also
//  selects the reply instruction (Roman Hinglish for Hindi-family modes).
//

import Foundation

enum MeetingLanguageMode: String, CaseIterable, Identifiable {
    case english = "en-IN"
    case hinglish = "mul-IN"
    case hindi = "hi-IN"

    var id: String { rawValue }

    static let defaultsKey = "meetingTranscriptionLanguage"

    static var current: MeetingLanguageMode {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let mode = MeetingLanguageMode(rawValue: raw) else {
            return .english
        }
        return mode
    }

    var displayName: String {
        switch self {
        case .english: return "English (India)"
        case .hinglish: return "Hinglish (mixed)"
        case .hindi: return "Hindi"
        }
    }

    /// Language code passed to Qwen3-ASR. English and Hinglish both use `"en"`
    /// so mixed Hindi/English stays in Roman script (verified in local
    /// benchmarks); pure Hindi uses `"hi"`.
    var whisperLanguageCode: String {
        switch self {
        case .english, .hinglish: return "en"
        case .hindi: return "hi"
        }
    }

    /// Language code for the alternative Whisper engines (Groq
    /// whisper-large-v3 and WhisperKit large-v3-turbo). Measured with
    /// large-v3-turbo: forcing "en" garbles Hinglish, while "hi" transcribes
    /// English questions perfectly and Hinglish/Hindi correctly, keeping tech
    /// terms in English. Hindi words come back in Devanagari.
    var alternativeWhisperLanguageCode: String {
        switch self {
        case .english: return "en"
        case .hinglish, .hindi: return "hi"
        }
    }

    /// Initial prompt that biases Whisper toward technical vocabulary and, for
    /// Hinglish/Hindi, Roman (Latin) script instead of Devanagari.
    var whisperInitialPrompt: String {
        let terms = "API, JSON, GitHub, Swift, Python, TypeScript, React, Docker, AWS, LLM, RAG, embedding, token, SRAM, LangChain, LangGraph, Kubernetes, PostgreSQL, gRPC."
        switch self {
        case .english:
            return "Technical terms: \(terms)"
        case .hinglish, .hindi:
            return "Write Roman Hinglish in Latin script. Technical terms: \(terms)"
        }
    }

    /// Closest locale supported by the legacy SFSpeechRecognizer (still used
    /// for push-to-talk microphone dictation). It has no `mul-IN`, so Hinglish
    /// falls back to Indian English, which keeps Hindi words in Roman script
    /// instead of forcing Devanagari.
    var legacyLocaleID: String {
        switch self {
        case .english, .hinglish: return "en-IN"
        case .hindi: return "hi-IN"
        }
    }

    var isHindiFamily: Bool {
        self == .hinglish || self == .hindi
    }

    /// Hinglish transcripts are shown in Roman script, so any Devanagari the
    /// engine writes is converted (HinglishTransliterator). Hindi keeps it.
    var romanizesTranscript: Bool {
        self == .hinglish
    }

    /// The meeting transcript text as it should be shown and sent to the AI.
    func displayTranscript(_ text: String) -> String {
        guard romanizesTranscript, HinglishTransliterator.containsDevanagari(text) else { return text }
        return HinglishTransliterator.romanize(text)
    }

    /// Extra system-prompt instruction for Hindi-family replies. English
    /// replies stay in English; Hindi/Hinglish replies are natural Hinglish in
    /// Roman (Latin) script rather than Devanagari.
    var responseInstruction: String? {
        guard isHindiFamily else { return nil }
        return """
        Language: Reply in natural Hinglish when the user or meeting is speaking Hindi or Hinglish. \
        Write Hindi words in Roman (Latin) script and English words in Latin script, mixed the way people actually speak. \
        Keep names, numbers, dates, and code identifiers exact. Do not use Devanagari unless quoting it. \
        The question may arrive in Devanagari; still write the reply in Roman letters.
        """
    }
}
