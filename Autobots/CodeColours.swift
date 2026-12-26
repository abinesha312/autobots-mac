import AppKit

/// Colours code like an editor, in three colours: green for keywords and text in quotes,
/// white for functions, types and numbers, blue for everything else. Comments are a dimmer blue.
enum CodeColours {
    static let base = NSColor(red: 0xC8 / 255, green: 0xE1 / 255, blue: 1, alpha: 1)
    /// Fluorescent green with a little black in it.
    static let green = NSColor(red: 0x32 / 255, green: 0xE0 / 255, blue: 0x12 / 255, alpha: 1)
    static let comment = NSColor(red: 0x7F / 255, green: 0xA3 / 255, blue: 0xCF / 255, alpha: 1)

    private static let plain: Set = ["text", "txt", "plaintext", "plain", "output", "console", "csv", "markdown", "md"]
    private static let hashed: Set = ["python", "py", "python3", "bash", "sh", "shell", "zsh", "ruby", "rb", "yaml", "yml", "r", "perl",
                                      "dockerfile", "docker", "toml", "makefile", "elixir", "pyspark"]

    private static let keywords: Set = [
        // Python, Ruby and shell
        "def", "class", "return", "if", "elif", "else", "for", "while", "in", "not", "and", "or", "is", "lambda", "try", "except", "finally",
        "raise", "with", "as", "from", "import", "pass", "break", "continue", "yield", "global", "nonlocal", "del", "assert", "async", "await",
        "None", "True", "False", "self", "match", "then", "fi", "do", "done", "esac", "echo", "export", "local", "end", "elsif", "unless",
        // C, C++, C#, Java, JavaScript, TypeScript, Go, Rust, Swift and Kotlin
        "case", "switch", "default", "goto", "const", "let", "var", "val", "function", "func", "fn", "fun", "new", "delete", "this", "super",
        "null", "nil", "undefined", "true", "false", "throw", "throws", "catch", "public", "private", "protected", "static", "final",
        "abstract", "interface", "extends", "implements", "enum", "struct", "union", "typedef", "using", "namespace", "template", "typename",
        "virtual", "override", "void", "int", "long", "short", "double", "float", "bool", "boolean", "char", "byte", "unsigned", "signed",
        "auto", "sizeof", "instanceof", "typeof", "of", "package", "go", "defer", "chan", "range", "type", "map", "select", "mut", "impl",
        "trait", "pub", "use", "mod", "where", "guard", "protocol", "extension", "init", "inout", "some", "any", "when", "object", "nullptr",
        "include", "define"
    ]

    private static let sql: Set = [
        "select", "from", "where", "join", "left", "right", "inner", "outer", "full", "cross", "on", "group", "by", "order", "having", "limit",
        "offset", "insert", "into", "values", "update", "set", "delete", "create", "table", "view", "index", "drop", "alter", "add", "primary",
        "key", "foreign", "references", "unique", "not", "null", "and", "or", "in", "is", "like", "between", "exists", "union", "all",
        "distinct", "as", "case", "when", "then", "else", "end", "with", "recursive", "over", "partition", "asc", "desc", "rows", "range",
        "preceding", "following", "unbounded", "current", "row", "default", "int", "integer", "varchar", "text", "date", "timestamp", "qualify"
    ]

    private static func scanner(comment: String) -> NSRegularExpression? {
        // 1 comment, 2 text in quotes, 3 number, 4 word, 5 the bracket of a call. A triple quote may still be streaming in.
        try? NSRegularExpression(pattern: "(" + comment + ")"
            + #"|("""[\s\S]*?(?:"""|\z)|'''[\s\S]*?(?:'''|\z)|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'|`[^`]*`)"#
            + #"|(\b\d[\w.]*)|([\p{L}_$][\w$]*)(\s*\()?"#)
    }
    private static let hashScanner = scanner(comment: "#[^\\n]*")
    private static let slashScanner = scanner(comment: "//[^\\n]*|/\\*[\\s\\S]*?(?:\\*/|\\z)")
    private static let sqlScanner = scanner(comment: "--[^\\n]*|/\\*[\\s\\S]*?(?:\\*/|\\z)")

    /// The parts of a code block that aren't the base blue. Ranges count from the start of the block.
    /// `language` is the word after the opening ```; without one, the code itself is looked at.
    static func parts(of code: String, language: String) -> [(range: NSRange, colour: NSColor)] {
        let name = language.lowercased()
        guard !plain.contains(name) else { return [] }
        let isSQL = name.contains("sql") || (name.isEmpty && code.range(of: "^\\s*(select|with|insert|update|create)\\s", options: [.regularExpression, .caseInsensitive]) != nil)
        // `//` divides in Python and `#` starts a line in C, so the comment mark depends on the language.
        let isHashed = hashed.contains(name) || (name.isEmpty && code.range(of: "[;{]\\s*(\\n|$|//)", options: .regularExpression) == nil)
        guard let scanner = isSQL ? sqlScanner : isHashed ? hashScanner : slashScanner else { return [] }
        let text = code as NSString
        return scanner.matches(in: code, range: NSRange(location: 0, length: text.length)).compactMap { match in
            func found(_ group: Int) -> Bool { match.range(at: group).location != NSNotFound }
            if found(1) { return (match.range, comment) }
            if found(2) { return (match.range, green) }
            if found(3) { return (match.range, .white) }
            let range = match.range(at: 4), word = text.substring(with: range)
            if isSQL ? sql.contains(word.lowercased()) : keywords.contains(word) { return (range, green) }
            // Calls, and names such as TreeNode: a capital with a small letter after it, so constants stay blue.
            let isType = !isSQL && word.first?.isUppercase == true && word.contains { $0.isLowercase }
            return found(5) || isType ? (range, .white) : nil
        }
    }
}
