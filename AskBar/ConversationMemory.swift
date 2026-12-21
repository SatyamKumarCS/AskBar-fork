//
//  ConversationMemory.swift
//  AskBar
//
//  Formats recent Q&A turns from the active session into a bounded context
//  block so follow-up questions remember what was asked and answered before.
//

import Foundation

enum ConversationMemory {
    static let defaultMaxTurns = 16
    static let defaultMaxCharacters = 3_500

    static func format(_ messages: [ConversationMessage],
                       maxTurns: Int = defaultMaxTurns,
                       maxCharacters: Int = defaultMaxCharacters) -> String {
        guard maxTurns > 0, maxCharacters > 0 else { return "" }

        let usable = messages.compactMap { message -> String? in
            guard !message.isError, !message.isStreaming else { return nil }
            let text = message.text
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return "\(label(for: message.role)): \(text)"
        }
        guard !usable.isEmpty else { return "" }

        let recent = usable.suffix(maxTurns)
        var selected: [String] = []
        var total = 0

        for line in recent.reversed() {
            let cost = line.count + (selected.isEmpty ? 0 : 1)
            if total + cost > maxCharacters {
                if selected.isEmpty {
                    let keep = max(1, maxCharacters - 1)
                    selected.append(String(line.prefix(keep)) + "…")
                }
                break
            }
            selected.append(line)
            total += cost
        }

        return selected.reversed().joined(separator: "\n")
    }

    private static func label(for role: ConversationRole) -> String {
        switch role {
        case .speaker:        return "Interviewer"
        case .user:           return "You"
        case .assistant:      return "Previous answer"
        case .autoSuggestion: return "Previous answer"
        }
    }
}
