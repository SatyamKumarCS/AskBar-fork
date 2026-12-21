//
//  ResumeStore.swift
//  AskBar
//
//  Stores an optional local resume (PDF/TXT/MD/RTF) and target-role notes
//  under Application Support so AI answers stay grounded in the user's real
//  background without polluting UserDefaults or sending anything when unused.
//

import Foundation
import AppKit
import Combine
import PDFKit
import UniformTypeIdentifiers

@MainActor
final class ResumeStore: ObservableObject {
    static let shared = ResumeStore()

    static let maxPromptCharacters = 6_000
    static let maxNotesCharacters = 1_000

    static let allowedContentTypes: [UTType] = [
        .pdf,
        .plainText,
        .rtf,
        UTType(filenameExtension: "md") ?? .plainText
    ]

    @Published private(set) var fileName: String = ""
    @Published private(set) var resumeText: String = ""
    @Published var roleNotes: String = "" {
        didSet {
            guard !isLoading else { return }
            persistRoleNotes()
        }
    }
    @Published var lastError: String = ""

    var hasResume: Bool {
        !resumeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Bounded resume text safe to inject into every AI system prompt.
    var promptResumeContext: String {
        Self.bounded(resumeText, maxCharacters: Self.maxPromptCharacters)
    }

    /// Bounded target-role notes safe to inject into every AI system prompt.
    var promptRoleNotes: String {
        Self.bounded(roleNotes, maxCharacters: Self.maxNotesCharacters)
    }

    private let storageDirectory: URL
    private var resumeFileURL: URL { storageDirectory.appendingPathComponent("resume.txt") }
    private var notesFileURL: URL { storageDirectory.appendingPathComponent("role-notes.txt") }
    private var metaFileURL: URL { storageDirectory.appendingPathComponent("resume-meta.json") }
    private var isLoading = false

    private struct Metadata: Codable {
        var fileName: String
    }

    init(storageDirectory: URL? = nil) {
        if let storageDirectory {
            self.storageDirectory = storageDirectory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.storageDirectory = base.appendingPathComponent("AskBar", isDirectory: true)
        }
        load()
    }

    // MARK: - Import / clear

    func chooseAndImportResume() {
        let panel = NSOpenPanel()
        panel.title = "Choose Resume"
        panel.message = "Select a PDF, TXT, MD, or RTF resume. AskBar stores only the extracted text locally."
        panel.allowedContentTypes = Self.allowedContentTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            importResume(from: url)
        }
    }

    @discardableResult
    func importResume(from url: URL) -> Bool {
        lastError = ""
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }

        do {
            let extracted = try Self.extractText(from: url)
            let cleaned = Self.normalizeText(extracted)
            guard !cleaned.isEmpty else {
                lastError = "No readable text found in \(url.lastPathComponent). If it is a scanned PDF, export it with selectable text or use a TXT/MD file."
                return false
            }

            try ensureStorageDirectory()
            try cleaned.write(to: resumeFileURL, atomically: true, encoding: .utf8)
            let meta = Metadata(fileName: url.lastPathComponent)
            let encoded = try JSONEncoder().encode(meta)
            try encoded.write(to: metaFileURL, options: .atomic)

            fileName = url.lastPathComponent
            resumeText = cleaned
            return true
        } catch {
            lastError = "Could not import \(url.lastPathComponent): \(error.localizedDescription)"
            return false
        }
    }

    func removeResume() {
        lastError = ""
        fileName = ""
        resumeText = ""
        try? FileManager.default.removeItem(at: resumeFileURL)
        try? FileManager.default.removeItem(at: metaFileURL)
    }

    // MARK: - Persistence

    private func load() {
        isLoading = true
        defer { isLoading = false }

        if let text = try? String(contentsOf: resumeFileURL, encoding: .utf8) {
            resumeText = Self.normalizeText(text)
        }
        if let data = try? Data(contentsOf: metaFileURL),
           let meta = try? JSONDecoder().decode(Metadata.self, from: data) {
            fileName = meta.fileName
        } else if !resumeText.isEmpty {
            fileName = "resume.txt"
        }
        if let notes = try? String(contentsOf: notesFileURL, encoding: .utf8) {
            roleNotes = notes
        }
    }

    private func persistRoleNotes() {
        let trimmed = roleNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if trimmed.isEmpty {
                if FileManager.default.fileExists(atPath: notesFileURL.path) {
                    try FileManager.default.removeItem(at: notesFileURL)
                }
            } else {
                try ensureStorageDirectory()
                try roleNotes.write(to: notesFileURL, atomically: true, encoding: .utf8)
            }
        } catch {
            lastError = "Could not save role notes: \(error.localizedDescription)"
        }
    }

    private func ensureStorageDirectory() throws {
        try FileManager.default.createDirectory(
            at: storageDirectory,
            withIntermediateDirectories: true
        )
    }

    // MARK: - Text extraction

    nonisolated static func extractText(from url: URL) throws -> String {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "pdf":
            guard let document = PDFDocument(url: url) else {
                throw ResumeStoreError.unreadablePDF
            }
            var pages: [String] = []
            pages.reserveCapacity(document.pageCount)
            for index in 0..<document.pageCount {
                if let pageText = document.page(at: index)?.string {
                    pages.append(pageText)
                }
            }
            return pages.joined(separator: "\n\n")
        case "rtf":
            let data = try Data(contentsOf: url)
            let attributed = try NSAttributedString(
                data: data,
                options: [.documentType: NSAttributedString.DocumentType.rtf],
                documentAttributes: nil
            )
            return attributed.string
        case "txt", "md", "markdown":
            return try String(contentsOf: url, encoding: .utf8)
        default:
            throw ResumeStoreError.unsupportedFormat(ext.isEmpty ? "unknown" : ext)
        }
    }

    nonisolated static func normalizeText(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "[ \t]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func bounded(_ raw: String, maxCharacters: Int) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxCharacters else { return trimmed }
        return String(trimmed.prefix(maxCharacters)) + "\n…[truncated]"
    }
}

enum ResumeStoreError: LocalizedError {
    case unreadablePDF
    case unsupportedFormat(String)

    var errorDescription: String? {
        switch self {
        case .unreadablePDF:
            return "The PDF file could not be opened."
        case .unsupportedFormat(let ext):
            return "Unsupported file format (.\(ext)). Use PDF, TXT, MD, or RTF."
        }
    }
}
