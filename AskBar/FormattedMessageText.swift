//
//  FormattedMessageText.swift
//  AskBar
//
//  Renders AI replies: prose with inline markdown (**bold**, `code`, *italic*)
//  and fenced ``` code blocks as monospaced panels with a language label and a
//  Copy button. Works while streaming — an unterminated fence is shown as code.
//  A trailing "Where: file — function (line N)" project pointer is shown as a
//  separate muted line so it isn't read out as part of the answer.
//

import SwiftUI
import AppKit

struct FormattedMessageText: View {
    let text: String
    var isError: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(Self.segments(of: text).enumerated()), id: \.offset) { _, segment in
                switch segment {
                case .prose(let prose):
                    Text(Self.inlineMarkdown(prose))
                        .font(.system(size: 13))
                        .foregroundStyle(isError ? Color.red : Color(NSColor.labelColor))
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .code(let language, let code):
                    CodeBlockView(language: language, code: code)
                case .location(let location):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 10, weight: .semibold))
                        Text(Self.inlineMarkdown(location))
                            .font(.system(size: 11))
                            .textSelection(.enabled)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
                }
            }
        }
    }

    // MARK: - Parsing

    enum Segment {
        case prose(String)
        case code(language: String, code: String)
        /// A "Where: path — function (line N)" pointer to project code.
        case location(String)
    }

    /// Matches "Where: …", "**Where:** …", "**Where**: …" at the start of a line.
    static func locationText(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        for prefix in ["**Where:**", "**Where**:", "Where:", "*Where:*"] where trimmed.hasPrefix(prefix) {
            return String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    static func segments(of text: String) -> [Segment] {
        var result: [Segment] = []
        var buffer: [String] = []
        var inCode = false
        var language = ""

        func flushProse() {
            let prose = buffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !prose.isEmpty { result.append(.prose(prose)) }
            buffer.removeAll()
        }

        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCode {
                    result.append(.code(language: language, code: buffer.joined(separator: "\n")))
                    buffer.removeAll()
                    inCode = false
                } else {
                    flushProse()
                    language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    inCode = true
                }
            } else if !inCode, let location = locationText(line) {
                flushProse()
                result.append(.location(location))
            } else if !inCode, trimmed.hasPrefix("#") {
                // Models occasionally emit headers despite instructions: show as bold.
                let heading = trimmed.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                buffer.append(heading.isEmpty ? "" : "**\(heading)**")
            } else {
                buffer.append(line)
            }
        }

        if inCode {
            // Still streaming (or the model forgot the closing fence).
            result.append(.code(language: language, code: buffer.joined(separator: "\n")))
        } else {
            flushProse()
        }
        return result
    }

    static func inlineMarkdown(_ prose: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: prose, options: options)) ?? AttributedString(prose)
    }
}

private struct CodeBlockView: View {
    let language: String
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(copied ? Color.green : Color.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.25))

            // Wrap rather than scroll sideways: a horizontal scroller nested in
            // the conversation's vertical scroll is awkward to use, and the bar
            // is wide enough (~80 monospaced columns) for typical solutions.
            Text(code)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Color(NSColor.labelColor))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.black.opacity(0.18))
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
    }
}
