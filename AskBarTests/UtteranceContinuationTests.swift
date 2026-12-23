import Testing
import Foundation
@testable import AskBar

@MainActor
struct UtteranceContinuationTests {
    private func message(_ role: ConversationRole, _ text: String) -> ConversationMessage {
        ConversationMessage(role: role, text: text, isStreaming: false, isError: false, timestamp: Date())
    }

    @Test func mergesAFragmentRightAfterTheQuestionAndItsAutoReply() {
        let speaker = message(.speaker, "What is the difference between")
        let reply = message(.assistant, "It depends…")
        let start = Date()
        let index = UtteranceContinuation.mergeTarget(in: [message(.user, "hi"), speaker, reply],
                                                      lastSpeakerID: speaker.id,
                                                      lastSpeakerAt: start,
                                                      lastAutoReplyID: reply.id,
                                                      now: start.addingTimeInterval(2))
        #expect(index == 1)
    }

    @Test func startsANewBubbleAfterTheWindowOrOtherActivity() {
        let speaker = message(.speaker, "Tell me about yourself.")
        let reply = message(.assistant, "Sure…")
        let start = Date()
        #expect(UtteranceContinuation.mergeTarget(in: [speaker, reply],
                                                  lastSpeakerID: speaker.id,
                                                  lastSpeakerAt: start,
                                                  lastAutoReplyID: reply.id,
                                                  now: start.addingTimeInterval(UtteranceContinuation.window + 1)) == nil)
        // The user typed something in between: never merge across it.
        #expect(UtteranceContinuation.mergeTarget(in: [speaker, reply, message(.user, "explain more")],
                                                  lastSpeakerID: speaker.id,
                                                  lastSpeakerAt: start,
                                                  lastAutoReplyID: reply.id,
                                                  now: start.addingTimeInterval(1)) == nil)
        #expect(UtteranceContinuation.mergeTarget(in: [speaker],
                                                  lastSpeakerID: nil,
                                                  lastSpeakerAt: start,
                                                  lastAutoReplyID: nil,
                                                  now: start) == nil)
    }
}
