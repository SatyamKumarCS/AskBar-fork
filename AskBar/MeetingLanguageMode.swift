//
//  MeetingLanguageMode.swift
//  AskBar
//
//  The remote-speaker transcription language for Meeting Mode. English is the
//  primary language; Hinglish and Hindi are the secondary modes. On macOS 26+
//  the mode selects a SpeechAnalyzer locale; on older macOS it selects the
//  closest legacy SFSpeechRecognizer locale.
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

    /// Locale passed to SpeechAnalyzer/SpeechTranscriber on macOS 26+.
    var speechAnalyzerLocaleID: String { rawValue }

    /// Closest locale supported by the legacy SFSpeechRecognizer. It has no
    /// `mul-IN`, so Hinglish falls back to Indian English, which keeps Hindi
    /// words in Roman script instead of forcing Devanagari.
    var legacyLocaleID: String {
        switch self {
        case .english, .hinglish: return "en-IN"
        case .hindi: return "hi-IN"
        }
    }

    var isHindiFamily: Bool {
        self == .hinglish || self == .hindi
    }

    /// Extra system-prompt instruction for Hindi-family replies. English
    /// replies stay in English; Hindi/Hinglish replies are natural Hinglish in
    /// Roman (Latin) script rather than Devanagari.
    var responseInstruction: String? {
        guard isHindiFamily else { return nil }
        return """
        Language: Reply in natural Hinglish when the user or meeting is speaking Hindi or Hinglish. \
        Write Hindi words in Roman (Latin) script and English words in Latin script, mixed the way people actually speak. \
        Keep names, numbers, dates, and code identifiers exact. Do not use Devanagari unless quoting it.
        """
    }
}
