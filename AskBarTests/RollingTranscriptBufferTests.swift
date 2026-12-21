import Testing
import Foundation
@testable import AskBar

@MainActor
struct RollingTranscriptBufferTests {
    @Test func prunesSegmentsOutsideTheWindow() {
        var buffer = RollingTranscriptBuffer()
        let now = Date(timeIntervalSince1970: 10_000)

        buffer.append("old", at: now.addingTimeInterval(-61), retaining: 60)
        buffer.append("fresh", at: now, retaining: 60)

        #expect(buffer.entries.count == 1)
        #expect(buffer.joined() == "fresh")
    }

    @Test func keepsOrderAndIgnoresBlankSegments() {
        var buffer = RollingTranscriptBuffer()
        let now = Date(timeIntervalSince1970: 10_000)

        buffer.append(" first ", at: now.addingTimeInterval(-2), retaining: 60)
        buffer.append("   ", at: now.addingTimeInterval(-1), retaining: 60)
        buffer.append("second", at: now, retaining: 60)

        #expect(buffer.joined() == "first second")
    }

    @Test func removeAllClearsEverything() {
        var buffer = RollingTranscriptBuffer()
        buffer.append("one", at: Date(), retaining: 60)
        buffer.removeAll()
        #expect(buffer.joined().isEmpty)
    }
}
