import AppKit
import SwiftUI

/// A message split into the parts that need their own layout. Everything else stays running text.
enum MarkdownBlock: Equatable {
    case text(String)
    case code(language: String?, text: String)
    case table(header: [String], alignments: [HorizontalAlignment], rows: [[String]])

    static func parse(_ source: String) -> [MarkdownBlock] {
        guard source.contains("```") || source.contains("~~~") || source.contains("|") else { return [.text(source)] }
        let lines = source.components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var text: [String] = []
        func flush() {
            let joined = text.joined(separator: "\n")
            if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                blocks.append(.text(joined.trimmingCharacters(in: .newlines)))
            }
            text = []
        }
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if let (fence, indent, language) = openingFence(line) {
                flush()
                var body: [String] = []
                i += 1
                while i < lines.count, !closes(lines[i], fence) {
                    // A fence inside a list is indented along with its contents.
                    body.append(String(lines[i].dropFirst(min(indent, lines[i].prefix { $0 == " " }.count))))
                    i += 1
                }
                i += 1   // the closing fence, or the end while it's still streaming
                blocks.append(.code(language: language, text: body.joined(separator: "\n")))
                continue
            }
            if i + 1 < lines.count, line.contains("|"), let alignments = delimiterRow(lines[i + 1]),
               case let header = cells(line), header.count == alignments.count {
                flush()
                var rows: [[String]] = []
                i += 2
                while i < lines.count, lines[i].contains("|"), openingFence(lines[i]) == nil {
                    var row = cells(lines[i])
                    row = Array(row.prefix(header.count)) + Array(repeating: "", count: max(0, header.count - row.count))
                    rows.append(row)
                    i += 1
                }
                blocks.append(.table(header: header, alignments: alignments, rows: rows))
                continue
            }
            text.append(line)
            i += 1
        }
        flush()
        return blocks.isEmpty ? [.text(source)] : blocks
    }

    private static func openingFence(_ line: String) -> (fence: String, indent: Int, language: String?)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let mark = trimmed.first, mark == "`" || mark == "~" else { return nil }
        let run = trimmed.prefix { $0 == mark }
        guard run.count >= 3 else { return nil }
        let info = trimmed.dropFirst(run.count).trimmingCharacters(in: .whitespaces)
        // ```like this``` on one line is inline code.
        if mark == "`", info.contains("`") { return nil }
        let language = info.split(separator: " ").first.map { $0.lowercased() }
        return (String(run), line.prefix { $0 == " " }.count, language)
    }

    private static func closes(_ line: String, _ fence: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.count >= fence.count && t.allSatisfy { $0 == fence.first }
    }

    /// The `| --- | :-: |` line under a table's header.
    private static func delimiterRow(_ line: String) -> [HorizontalAlignment]? {
        guard line.contains("-"), line.allSatisfy({ "|-: \t".contains($0) }) else { return nil }
        let parts = cells(line)
        guard !parts.isEmpty, parts.allSatisfy({ $0.contains("-") }), line.contains("|") else { return nil }
        return parts.map { $0.hasSuffix(":") ? ($0.hasPrefix(":") ? .center : .trailing) : .leading }
    }

    /// The cells of one row, leaving alone escaped pipes and ones inside `code`.
    static func cells(_ line: String) -> [String] {
        var out = [""]
        var inCode = false
        var escaped = false
        for c in line.trimmingCharacters(in: .whitespaces) {
            if escaped {
                out[out.count - 1] += c == "|" ? "|" : "\\\(c)"
                escaped = false
            } else if c == "\\" {
                escaped = true
            } else if c == "|", !inCode {
                out.append("")
            } else {
                if c == "`" { inCode.toggle() }
                out[out.count - 1].append(c)
            }
        }
        if escaped { out[out.count - 1] += "\\" }
        if out.count > 1, out.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { out.removeFirst() }
        if out.count > 1, out.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { out.removeLast() }
        return out.map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

/// Colours for code: comments, strings, numbers and keywords. Good enough to read by, for any language.
enum SyntaxHighlighter {
    enum Kind { case comment, string, number, keyword }

    static func tokens(in code: String, language: String?) -> [(range: Range<String.Index>, kind: Kind)] {
        let lang = language ?? ""
        if ["text", "txt", "plain", "plaintext", "output", "log", "diff", "markdown", "md"].contains(lang) { return [] }
        let hash = hashComments.contains(lang)
        let slashes = !hash && !["sql", "lua", "haskell", "hs", "html", "xml", "json"].contains(lang)
        let dashes = ["sql", "lua", "haskell", "hs"].contains(lang)
        var out: [(Range<String.Index>, Kind)] = []
        var i = code.startIndex
        func starts(_ s: String) -> Bool { code[i...].hasPrefix(s) }
        func endOfLine() -> String.Index { code[i...].firstIndex(of: "\n") ?? code.endIndex }
        while i < code.endIndex {
            let c = code[i]
            let start = i
            let atWord = i == code.startIndex || !isWord(code[code.index(before: i)])
            if (slashes && starts("//") && !(i > code.startIndex && code[code.index(before: i)] == ":"))
                || (dashes && starts("--")) || (hash && c == "#" && (atWord && (i == code.startIndex || code[code.index(before: i)].isWhitespace))) {
                i = endOfLine()
                out.append((start..<i, .comment))
            } else if slashes && starts("/*") {
                let body = code.index(i, offsetBy: 2)
                i = code.range(of: "*/", range: body..<code.endIndex)?.upperBound ?? code.endIndex
                out.append((start..<i, .comment))
            } else if starts("<!--") {
                i = code.range(of: "-->", range: i..<code.endIndex)?.upperBound ?? code.endIndex
                out.append((start..<i, .comment))
            } else if c == "\"" || c == "`" || (c == "'" && atWord) {
                let triple = String(repeating: c, count: 3)
                if c != "`", starts(triple) {
                    let body = code.index(i, offsetBy: 3)
                    i = code.range(of: triple, range: body..<code.endIndex)?.upperBound ?? code.endIndex
                } else {
                    i = code.index(after: i)
                    while i < code.endIndex, code[i] != c, c == "`" || code[i] != "\n" {
                        if code[i] == "\\", code.index(after: i) < code.endIndex { i = code.index(after: i) }
                        i = code.index(after: i)
                    }
                    if i < code.endIndex, code[i] == c { i = code.index(after: i) }
                }
                out.append((start..<i, .string))
            } else if c.isASCII, c.isNumber, atWord {
                while i < code.endIndex, isWord(code[i]) || code[i] == "." { i = code.index(after: i) }
                out.append((start..<i, .number))
            } else if isWord(c) {
                while i < code.endIndex, isWord(code[i]) { i = code.index(after: i) }
                if keywords.contains(lang == "sql" ? code[start..<i].lowercased() : String(code[start..<i])) {
                    out.append((start..<i, .keyword))
                }
            } else {
                i = code.index(after: i)
            }
        }
        return out
    }

    static func attributed(_ code: String, language: String?) -> AttributedString {
        var out = AttributedString(code)
        // Colouring a huge paste on every redraw isn't worth it.
        guard code.utf8.count < 20_000 else { return out }
        for (range, kind) in tokens(in: code, language: language) {
            guard let lower = AttributedString.Index(range.lowerBound, within: out),
                  let upper = AttributedString.Index(range.upperBound, within: out) else { continue }
            out[lower..<upper].foregroundColor = switch kind {
            case .comment: .secondary
            case .string: Color(nsColor: .systemRed)
            case .number: Color(nsColor: .systemBlue)
            case .keyword: Color(nsColor: .systemPurple)
            }
        }
        return out
    }

    private static func isWord(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }

    private static let hashComments: Set<String> = [
        "python", "py", "sh", "bash", "zsh", "shell", "console", "fish", "ruby", "rb", "yaml", "yml", "toml", "ini", "conf",
        "perl", "r", "make", "makefile", "dockerfile", "elixir", "nix", "env",
    ]

    private static let keywords: Set<String> = Set("""
        and as async await begin break case catch class const continue def default defer del delete do done elif else elsif end \
        enum esac except export extends extension extern false fi final finally fn for foreach from func function go goto guard if impl \
        implements import in include init inout interface internal is lambda let local loop match mod module mut namespace new nil \
        none None not null of open operator or override package pass private protocol pub public raise return self Self static \
        struct super switch template then this throw throws trait true True False try type typealias typedef typeof undefined \
        union unless until use using var virtual void volatile where while with yield select insert update set join \
        inner outer left right on group by order having limit values into create table alter drop index view distinct
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}

/// A fenced code block in a message.
struct CodeBlockView: View {
    @Environment(AppModel.self) private var model
    let language: String?
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language ?? "Code").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer(minLength: 12)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc").font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Copy Code")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()
            ScrollView(.horizontal) {
                Text(SyntaxHighlighter.attributed(code, language: language))
                    .font(.system(size: model.appearance.textSize - 1, design: .monospaced))
                    .foregroundStyle(Color.primary)
                    .textSelection(.enabled)
                    .fixedSize()
                    .padding(10)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
        .foregroundStyle(Color.primary)
        .background(Color.chatBackground, in: .rect(cornerRadius: 10, style: .continuous))
        .clipShape(.rect(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
    }
}

struct TableView: View {
    let header: [String]
    let alignments: [HorizontalAlignment]
    let rows: [[String]]

    var body: some View {
        // Only a table wider than the bubble needs to scroll.
        ViewThatFits(in: .horizontal) {
            grid
            ScrollView(.horizontal) { grid }
        }
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
    }

    private var grid: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            row(header, bold: true)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, cells in
                Divider().gridCellUnsizedAxes(.horizontal)
                row(cells, bold: false)
            }
        }
    }

    private func row(_ cells: [String], bold: Bool) -> some View {
        GridRow {
            ForEach(Array(cells.enumerated()), id: \.offset) { i, cell in
                Text(MessageRow.render(cell))
                    .fontWeight(bold ? .semibold : nil)
                    .textSelection(.enabled)
                    .frame(maxWidth: 260, alignment: Alignment(horizontal: alignments[i], vertical: .top))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .gridColumnAlignment(alignments[i])
            }
        }
        .background(bold ? AnyShapeStyle(.fill.quaternary) : AnyShapeStyle(.clear))
    }
}
