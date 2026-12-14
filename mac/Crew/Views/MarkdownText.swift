import AppKit
import SwiftUI

/// Splits a message into prose and fenced code blocks.
enum MarkdownBlock: Hashable {
    case text(String)
    case code(language: String, code: String)

    static func parse(_ source: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var prose: [String] = []
        var code: [String] = []
        var lang = ""
        var inCode = false
        func flushProse() {
            let t = prose.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !t.isEmpty { blocks.append(.text(t)) }
            prose = []
        }
        for line in source.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCode {
                    blocks.append(.code(language: lang, code: code.joined(separator: "\n")))
                    code = []
                    inCode = false
                } else {
                    flushProse()
                    lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    inCode = true
                }
            } else if inCode {
                code.append(line)
            } else {
                prose.append(line)
            }
        }
        if inCode { blocks.append(.code(language: lang, code: code.joined(separator: "\n"))) }
        flushProse()
        return blocks
    }

    /// Inline markdown (bold, italics, `code`, links) plus simple headings and bullets.
    static func attributed(_ text: String, highlight: String? = nil) -> AttributedString {
        let lines = text.components(separatedBy: "\n").map { line -> String in
            var l = line
            if let r = l.range(of: "^\\s*[-*+] ", options: .regularExpression) { l.replaceSubrange(r, with: "• ") }
            if let r = l.range(of: "^#{1,6} ", options: .regularExpression) { l = "**" + l[r.upperBound...] + "**" }
            return l
        }
        let joined = lines.joined(separator: "\n")
        var out = (try? AttributedString(markdown: joined, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(joined)
        if let q = highlight, !q.isEmpty {
            var search = out.startIndex..<out.endIndex
            while let r = out[search].range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) {
                out[r].backgroundColor = Color.yellow.opacity(0.55)
                out[r].foregroundColor = Color.black
                search = r.upperBound..<out.endIndex
            }
        }
        return out
    }
}

struct MarkdownText: View {
    let text: String
    var isMine = false
    var highlight: String? = nil

    var body: some View {
        let blocks = MarkdownBlock.parse(text)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .text(let t):
                    Text(MarkdownBlock.attributed(t, highlight: highlight))
                        .tint(isMine ? .white : .accentColor)
                        .fixedSize(horizontal: false, vertical: true)
                case .code(let lang, let code):
                    CodeBlockView(language: lang, code: code, onBlue: isMine)
                }
            }
        }
    }
}

struct CodeBlockView: View {
    let language: String
    let code: String
    var onBlue = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .labelStyle(.iconOnly)
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Copy code")
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .fixedSize(horizontal: true, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(onBlue ? 0.92 : 0.7), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
    }
}
