import Testing
import Foundation
@testable import AskBar

@MainActor
struct ConversationMemoryTests {
    private func message(_ role: ConversationRole,
                         _ text: String,
                         streaming: Bool = false,
                         error: Bool = false) -> ConversationMessage {
        ConversationMessage(role: role,
                            text: text,
                            isStreaming: streaming,
                            isError: error,
                            timestamp: Date())
    }

    @Test func formatsRolesInOrderAndSkipsErrorsAndStreaming() {
        let formatted = ConversationMemory.format([
            message(.speaker, "Tell me about caching."),
            message(.assistant, "We used Redis in front of Postgres."),
            message(.assistant, "Error: timeout", error: true),
            message(.assistant, "Typing...", streaming: true),
            message(.user, "How do I explain invalidation?"),
            message(.autoSuggestion, "Use TTL plus event-driven deletes.")
        ])

        #expect(formatted == """
        Interviewer: Tell me about caching.
        Previous answer: We used Redis in front of Postgres.
        You: How do I explain invalidation?
        Previous answer: Use TTL plus event-driven deletes.
        """)
    }

    @Test func respectsTurnAndCharacterCaps() {
        let messages = (1...10).map { message(.speaker, "Question number \($0)") }
        let limitedTurns = ConversationMemory.format(messages, maxTurns: 3, maxCharacters: 1_000)
        #expect(limitedTurns == """
        Interviewer: Question number 8
        Interviewer: Question number 9
        Interviewer: Question number 10
        """)

        let limitedChars = ConversationMemory.format(messages, maxTurns: 10, maxCharacters: 50)
        #expect(limitedChars == "Interviewer: Question number 10")
        #expect(limitedChars.count <= 50)
    }

    @Test func returnsEmptyWhenNoUsableMessagesExist() {
        let formatted = ConversationMemory.format([
            message(.assistant, "   ", streaming: false),
            message(.assistant, "oops", error: true)
        ])
        #expect(formatted.isEmpty)
    }
}
