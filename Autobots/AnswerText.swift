import Foundation

/// Turns the AI's Markdown into the text that is shown, plus where the special parts are.
/// Positions count UTF-16 units, like the text system and the speech follower do.
struct AnswerText: Equatable {
    enum Style { case bold, heading, inlineCode, code, table }

    struct Span: Equatable {
        var style: Style
        var location: Int
        var length: Int
        /// The word after the opening ```, for code.
        var language = ""
        var range: NSRange { NSRange(location: location, length: length) }
    }

    private(set) var text = ""
    private(set) var spans: [Span] = []
    private var length = 0

    init(_ markdown: String) {
        var lines = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")[...]
        while let line = lines.popFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                let language = trimmed.drop { $0 == "`" }.prefix { !$0.isWhitespace && $0 != "{" }
                var code: [String] = []
                while let next = lines.popFirst(), !next.trimmingCharacters(in: .whitespaces).hasPrefix("```") { code.append(next) }
                while code.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { code.removeLast() }
                if !code.isEmpty { block(code.joined(separator: "\n"), .code, language: String(language)) }
            } else if trimmed.hasPrefix("|"), trimmed.count > 1 {
                var rows = [trimmed]
                while let next = lines.first?.trimmingCharacters(in: .whitespaces), next.hasPrefix("|") {
                    rows.append(next)
                    lines.removeFirst()
                }
                table(rows)
            } else if trimmed.range(of: "^([-*_])\\1{2,}$", options: .regularExpression) != nil {
                continue // a horizontal rule
            } else if let hashes = trimmed.range(of: "^#{1,6}\\s+", options: .regularExpression) {
                let start = length
                inline(String(trimmed[hashes.upperBound...]).replacingOccurrences(of: "**", with: ""))
                spans.append(Span(style: .heading, location: start, length: length - start))
                add("\n")
            } else if let bullet = line.range(of: "^\\s*[-*+]\\s+", options: .regularExpression) {
                let indent = line[bullet].prefix { $0 == " " || $0 == "\t" }
                add(String(indent) + "• ")
                inline(String(line[bullet.upperBound...]))
                add("\n")
            } else {
                inline(line)
                add("\n")
            }
        }
        trimEnd()
    }

    /// The same text with code and tables blanked out, position for position: nobody reads those aloud.
    static func spoken(_ text: String, _ spans: [Span]) -> String {
        let silent = spans.filter { $0.style == .code || $0.style == .table }
        guard !silent.isEmpty else { return text }
        let result = NSMutableString(string: text)
        for span in silent where NSMaxRange(span.range) <= result.length {
            result.replaceCharacters(in: span.range, with: String(repeating: " ", count: span.length))
        }
        return result as String
    }

    // MARK: Building

    private mutating func add(_ string: String) {
        text += string
        length += string.utf16.count
    }

    private mutating func block(_ string: String, _ style: Style, language: String = "") {
        let start = length
        add(string)
        spans.append(Span(style: style, location: start, length: length - start, language: language))
        add("\n")
    }

    /// Bold, code and links inside a line. Unfinished marks (still streaming in) are dropped.
    private mutating func inline(_ line: String) {
        let c = Array(line)
        var i = 0, plain = "", boldStart: Int?
        func find(_ mark: Character, from: Int) -> Int? { from < c.count ? c[from...].firstIndex(of: mark) : nil }
        while i < c.count {
            if c[i] == "`" {
                add(plain); plain = ""
                let end = find("`", from: i + 1) ?? c.count
                let start = length
                add(String(c[(i + 1)..<max(end, i + 1)]))
                if length > start { spans.append(Span(style: .inlineCode, location: start, length: length - start)) }
                i = end + 1
            } else if c[i] == "*", i + 1 < c.count, c[i + 1] == "*" {
                add(plain); plain = ""
                if let start = boldStart {
                    if length > start { spans.append(Span(style: .bold, location: start, length: length - start)) }
                    boldStart = nil
                } else {
                    boldStart = length
                }
                i += 2
            } else if c[i] == "[", let close = find("]", from: i), close + 1 < c.count, c[close + 1] == "(",
                      let end = find(")", from: close + 1) {
                plain += String(c[(i + 1)..<close])
                i = end + 1
            } else if c[i] == "*", i + 1 < c.count, !c[i + 1].isWhitespace, let end = find("*", from: i + 1),
                      !c[end - 1].isWhitespace, end + 1 == c.count || !c[end + 1].isLetter {
                plain += String(c[(i + 1)..<end])
                i = end + 1
            } else {
                plain.append(c[i])
                i += 1
            }
        }
        add(plain)
        if let start = boldStart, length > start { spans.append(Span(style: .bold, location: start, length: length - start)) }
    }

    private mutating func table(_ lines: [String]) {
        var rows = lines.map { line in
            line.trimmingCharacters(in: CharacterSet(charactersIn: "|")).components(separatedBy: "|").map {
                $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            }
        }
        rows.removeAll { $0.allSatisfy { !$0.isEmpty && $0.allSatisfy { "-: ".contains($0) } } }
        guard let columns = rows.map(\.count).max(), columns > 0 else { return }
        let widths = (0..<columns).map { column in rows.map { column < $0.count ? $0[column].count : 0 }.max() ?? 0 }
        if widths.reduce(0, +) + 3 * columns <= 58 {
            let drawn = rows.map { row in
                (0..<columns).map { column in
                    let cell = column < row.count ? row[column] : ""
                    return cell + String(repeating: " ", count: widths[column] - cell.count)
                }.joined(separator: "   ")
            }
            block(drawn.joined(separator: "\n"), .table)
        } else {
            // Too wide for columns: one short block per row.
            for (n, row) in rows.enumerated() where n > 0 {
                let start = length
                add(row.first ?? "")
                spans.append(Span(style: .bold, location: start, length: length - start))
                add("\n")
                for (column, cell) in row.enumerated().dropFirst() where !cell.isEmpty {
                    let name = column < rows[0].count ? rows[0][column] : ""
                    add("• " + (name.isEmpty ? "" : name + ": ") + cell + "\n")
                }
            }
        }
    }

    private mutating func trimEnd() {
        while let last = text.last, last.isWhitespace { text.removeLast() }
        length = text.utf16.count
        spans = spans.compactMap {
            guard $0.location < length else { return nil }
            return Span(style: $0.style, location: $0.location, length: min($0.length, length - $0.location), language: $0.language)
        }
    }
}
