import Testing
import Foundation
@testable import AskBar

@MainActor
struct ResumeStoreTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AskBarResumeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func importsPersistsAndRemovesTextResume() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sample = dir.appendingPathComponent("cv.txt")
        try "Aryan Kinha\r\nBuilt   AskBar in Swift.\n\n\n\nCut latency by 40%.".write(
            to: sample,
            atomically: true,
            encoding: .utf8
        )

        let store = ResumeStore(storageDirectory: dir.appendingPathComponent("store"))
        #expect(store.importResume(from: sample))
        #expect(store.hasResume)
        #expect(store.fileName == "cv.txt")
        #expect(store.resumeText == "Aryan Kinha\nBuilt AskBar in Swift.\n\nCut latency by 40%.")
        store.roleNotes = "Staff iOS/macOS Engineer"

        let reloaded = ResumeStore(storageDirectory: dir.appendingPathComponent("store"))
        #expect(reloaded.hasResume)
        #expect(reloaded.fileName == "cv.txt")
        #expect(reloaded.roleNotes == "Staff iOS/macOS Engineer")

        reloaded.removeResume()
        #expect(!reloaded.hasResume)
        #expect(reloaded.fileName.isEmpty)
        #expect(reloaded.resumeText.isEmpty)
    }

    @Test func rejectsEmptyAndUnsupportedFiles() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let emptyFile = dir.appendingPathComponent("empty.txt")
        try "   \n\t ".write(to: emptyFile, atomically: true, encoding: .utf8)

        let badExt = dir.appendingPathComponent("resume.docx")
        try "fake".write(to: badExt, atomically: true, encoding: .utf8)

        let store = ResumeStore(storageDirectory: dir.appendingPathComponent("store"))
        #expect(!store.importResume(from: emptyFile))
        #expect(!store.lastError.isEmpty)
        #expect(!store.importResume(from: badExt))
        #expect(store.lastError.contains("Unsupported file format"))
    }

    @Test func boundsLongContextForPrompts() {
        let long = String(repeating: "x", count: ResumeStore.maxPromptCharacters + 100)
        let bounded = ResumeStore.bounded(long, maxCharacters: ResumeStore.maxPromptCharacters)
        #expect(bounded.hasSuffix("[truncated]"))
        #expect(bounded.count < long.count)
    }
}
