//
//  HinglishTransliterator.swift
//  AskBar
//
//  Converts Devanagari (what Whisper outputs for Hindi speech) into the
//  Roman-script Hinglish people actually type: "अब रिलोकेट कर लोगे" →
//  "ab riloket kar loge". Runs locally and instantly — no model, no network.
//
//  Uses everyday Hinglish spelling rather than formal transliteration:
//  retroflex and dental letters share one spelling (ट/त → t), long vowels
//  are mostly single letters (करना → karna), and the inherent "a" is dropped
//  where Hindi speakers drop it (schwa deletion: कहते → kahte, अब → ab).
//  Latin text (English tech terms Whisper already wrote in English) is kept.
//

import Foundation

enum HinglishTransliterator {

    /// True if the text contains any Devanagari letters.
    static func containsDevanagari(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x0900...0x097F).contains($0.value) }
    }

    static func romanize(_ text: String) -> String {
        guard containsDevanagari(text) else { return text }
        var output = ""
        var word: [Unicode.Scalar] = []
        for scalar in text.unicodeScalars {
            if isDevanagariLetter(scalar) {
                word.append(scalar)
            } else {
                if !word.isEmpty { output += romanizeWord(word); word.removeAll() }
                switch scalar.value {
                case 0x0964: output += "."          // ।
                case 0x0965: output += "."          // ॥
                case 0x0966...0x096F:               // Devanagari digits
                    output += String(scalar.value - 0x0966)
                default: output.unicodeScalars.append(scalar)
                }
            }
        }
        if !word.isEmpty { output += romanizeWord(word) }
        return output
    }

    // MARK: - Tables

    private static let consonants: [UInt32: String] = [
        0x0915: "k", 0x0916: "kh", 0x0917: "g", 0x0918: "gh", 0x0919: "n",
        0x091A: "ch", 0x091B: "chh", 0x091C: "j", 0x091D: "jh", 0x091E: "n",
        0x091F: "t", 0x0920: "th", 0x0921: "d", 0x0922: "dh", 0x0923: "n",
        0x0924: "t", 0x0925: "th", 0x0926: "d", 0x0927: "dh", 0x0928: "n",
        0x092A: "p", 0x092B: "ph", 0x092C: "b", 0x092D: "bh", 0x092E: "m",
        0x092F: "y", 0x0930: "r", 0x0932: "l", 0x0935: "v",
        0x0936: "sh", 0x0937: "sh", 0x0938: "s", 0x0939: "h",
        // Precomposed nukta letters
        0x0958: "q", 0x0959: "kh", 0x095A: "gh", 0x095B: "z",
        0x095C: "d", 0x095D: "rh", 0x095E: "f", 0x095F: "y",
    ]

    /// Consonant + nukta (़) spelled as two code points.
    private static let nuktaForms: [UInt32: String] = [
        0x0915: "q", 0x0916: "kh", 0x0917: "gh", 0x091C: "z",
        0x0921: "d", 0x0922: "rh", 0x092B: "f",
    ]

    private static let independentVowels: [UInt32: String] = [
        0x0905: "a", 0x0906: "aa", 0x0907: "i", 0x0908: "i", 0x0909: "u",
        0x090A: "oo", 0x090B: "ri", 0x090F: "e", 0x0910: "ai", 0x0911: "o",
        0x0913: "o", 0x0914: "au",
    ]

    private static let vowelSigns: [UInt32: String] = [
        0x093E: "a", 0x093F: "i", 0x0940: "i", 0x0941: "u", 0x0942: "u",
        0x0943: "ri", 0x0947: "e", 0x0948: "ai", 0x0949: "o", 0x094B: "o",
        0x094C: "au",
    ]

    private static let virama: UInt32 = 0x094D
    private static let nukta: UInt32 = 0x093C
    private static let anusvara: UInt32 = 0x0902
    private static let chandrabindu: UInt32 = 0x0901
    private static let visarga: UInt32 = 0x0903

    private static func isDevanagariLetter(_ s: Unicode.Scalar) -> Bool {
        (0x0900...0x0963).contains(s.value) || (0x0971...0x097F).contains(s.value)
    }

    // MARK: - Word conversion

    /// One syllable-ish unit: consonant cluster + vowel (+ nasal / visarga).
    private struct Unit {
        var consonant: String = ""      // "" for an independent vowel
        var vowel: String? = nil        // nil = inherent "a" (may be dropped)
        var explicitVowel = false       // vowel came from a sign / letter
        var nasal = false
        var visarga = false
        var isIndependentVowel = false
        var isCluster = false           // conjunct, e.g. र्न → "rn"
    }

    /// Everyday spellings for very common words.
    private static let commonWords: [String: String] = [
        "में": "mein", "मैं": "main", "है": "hai", "हैं": "hain", "नहीं": "nahi",
        "यह": "yeh", "वह": "woh", "ये": "ye", "वो": "wo", "क्यों": "kyun",
        "हूँ": "hoon", "हूं": "hoon", "हाँ": "haan", "हां": "haan",
    ]

    private static func romanizeWord(_ scalars: [Unicode.Scalar]) -> String {
        var word = ""
        word.unicodeScalars.append(contentsOf: scalars)
        if let common = commonWords[word] { return common }
        return romanizeLetters(scalars)
            .replacingOccurrences(of: "chchh", with: "chh")
            .replacingOccurrences(of: "chch", with: "chh")
    }

    private static func romanizeLetters(_ scalars: [Unicode.Scalar]) -> String {
        var units: [Unit] = []
        var i = 0
        while i < scalars.count {
            let v = scalars[i].value
            if var c = consonants[v] {
                if i + 1 < scalars.count, scalars[i + 1].value == nukta {
                    c = nuktaForms[v] ?? c
                    i += 1
                }
                var unit = Unit(consonant: c)
                if i + 1 < scalars.count, scalars[i + 1].value == virama {
                    // Half consonant: merge into the following consonant's cluster.
                    unit.vowel = ""
                    unit.explicitVowel = true
                    i += 1
                } else if i + 1 < scalars.count, let sign = vowelSigns[scalars[i + 1].value] {
                    unit.vowel = sign
                    unit.explicitVowel = true
                    i += 1
                }
                units.append(unit)
            } else if let vowel = independentVowels[v] {
                var unit = Unit(consonant: "", vowel: vowel, explicitVowel: true)
                unit.isIndependentVowel = true
                units.append(unit)
            } else if v == anusvara || v == chandrabindu {
                if !units.isEmpty { units[units.count - 1].nasal = true }
            } else if v == visarga {
                if !units.isEmpty { units[units.count - 1].visarga = true }
            }
            i += 1
        }

        // Merge half consonants (vowel == "") into the next unit's cluster.
        var merged: [Unit] = []
        var pendingCluster = ""
        for unit in units {
            if unit.vowel == "" && !unit.isIndependentVowel {
                pendingCluster += unit.consonant
                continue
            }
            var u = unit
            u.isCluster = !pendingCluster.isEmpty
            u.consonant = pendingCluster + u.consonant
            pendingCluster = ""
            merged.append(u)
        }
        if !pendingCluster.isEmpty {
            merged.append(Unit(consonant: pendingCluster, vowel: "", explicitVowel: true))
        }

        // Schwa deletion on inherent vowels.
        let count = merged.count
        var dropped = [Bool](repeating: false, count: count)
        for k in 0..<count where merged[k].vowel == nil && !merged[k].nasal {
            let isLast = k == count - 1
            if isLast {
                // Keep "a" in one-syllable words (न → na) and after clusters (मित्र → mitra).
                // Keep it after clusters that need it: मित्र → mitra, भविष्य → bhavishya.
                let consonant = merged[k].consonant
                let keepsA = ["ksh", "tr", "pr", "br", "dr", "gr", "kr", "shr"].contains(consonant)
                    || (merged[k].isCluster && consonant.hasSuffix("y"))
                dropped[k] = count > 1 && !keepsA
            } else if k > 0,
                      !dropped[k - 1],
                      merged[k + 1].consonant != "",
                      !merged[k + 1].isCluster,
                      k + 1 < count - 1 || merged[k + 1].explicitVowel {
                // V C a C V  →  V C C V   (कहते → kahte, करना → karna)
                dropped[k] = true
            }
        }

        var out = ""
        for k in 0..<count {
            let u = merged[k]
            var vowel = dropped[k] ? "" : (u.vowel ?? "a")
            // Hinglish spellings people expect.
            if u.isIndependentVowel, k > 0, u.vowel == "e" { vowel = "ye" }        // लिए → liye
            if u.nasal {
                if vowel == "a" && u.explicitVowel { vowel = "aa" }                 // हाँ → haan
                if vowel == "u" { vowel = "oo" }                                     // हूँ → hoon
            }
            out += u.consonant + vowel
            if u.nasal { out += "n" }
            if u.visarga { out += "h" }
        }
        return out
    }
}
