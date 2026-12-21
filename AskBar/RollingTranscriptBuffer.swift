//
//  RollingTranscriptBuffer.swift
//  AskBar
//
//  A small, testable time-windowed buffer for finalized meeting transcript
//  segments. Kept separate from MeetingAudioCapture so pruning behavior can
//  be unit tested without ScreenCaptureKit or speech permissions.
//

import Foundation

struct RollingTranscriptBuffer {
    private(set) var entries: [(date: Date, text: String)] = []

    mutating func append(_ text: String, at date: Date, retaining duration: TimeInterval) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        entries.append((date: date, text: trimmed))
        prune(now: date, retaining: duration)
    }

    mutating func prune(now: Date, retaining duration: TimeInterval) {
        let window = max(1, duration)
        entries.removeAll { now.timeIntervalSince($0.date) > window }
    }

    mutating func removeAll() {
        entries.removeAll()
    }

    func joined() -> String {
        entries.map(\.text).joined(separator: " ")
    }
}
