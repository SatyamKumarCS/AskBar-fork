//
//  UtteranceContinuation.swift
//  AskBar
//
//  Meeting utterances are cut after a short pause so replies start fast. If
//  the speaker was only pausing mid-question, the rest arrives within a few
//  seconds as a new utterance. It is merged into the previous speaker bubble
//  and the whole question is answered again.
//

import Foundation

enum UtteranceContinuation {
    /// A fragment arriving this soon after the previous one continues it.
    static let window: TimeInterval = 4.0

    /// Index of the speaker message the new fragment continues, or nil to
    /// start a new bubble. Merges only when nothing but the automatic reply
    /// to that speaker message has been added since (no typed prompt, no
    /// suggestion, no screen solve in between).
    static func mergeTarget(in messages: [ConversationMessage],
                            lastSpeakerID: UUID?,
                            lastSpeakerAt: Date,
                            lastAutoReplyID: UUID?,
                            now: Date) -> Int? {
        guard let lastSpeakerID,
              now.timeIntervalSince(lastSpeakerAt) <= window,
              let index = messages.firstIndex(where: { $0.id == lastSpeakerID }),
              messages[index].role == .speaker,
              messages[(index + 1)...].allSatisfy({ $0.id == lastAutoReplyID }) else {
            return nil
        }
        return index
    }
}
