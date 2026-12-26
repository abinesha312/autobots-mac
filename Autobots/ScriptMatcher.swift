import Foundation

/// Maps recognised speech onto the script. Pure logic: no audio, no UI.
struct ScriptMatcher {
    struct Word: Equatable {
        let norm: String
        let range: NSRange
        /// Inside [stage directions], which are never spoken.
        let isDirection: Bool
    }

    private(set) var words: [Word] = []
    /// Index of the next word to be read.
    private(set) var cursor = 0

    private var script = ""
    private var consumed = 0
    private var recent: [(token: String, hit: Bool)] = []

    private static let nearWindow = 5
    private static let phraseLength = 4

    // MARK: Script

    /// Replaces the script. If everything up to the current word is unchanged
    /// (e.g. an answer that is still streaming in), the reading position is kept.
    mutating func setScript(_ text: String) {
        guard text != script else { return }
        let old = script as NSString
        let keep: Bool = {
            guard cursor > 0, cursor <= words.count else { return false }
            let readEnd = NSMaxRange(words[cursor - 1].range)
            let new = text as NSString
            return new.length >= readEnd && new.substring(to: readEnd) == old.substring(to: readEnd)
        }()
        script = text
        words = Self.tokenizeScript(text)
        if keep {
            cursor = min(cursor, words.count)
        } else {
            restart()
        }
    }

    mutating func restart() {
        cursor = 0
        recent = []
        skipDirections()
    }

    /// Call when a new recognition session starts: its transcript begins from zero.
    mutating func beginSession() {
        consumed = 0
    }

    // MARK: Progress

    var isFinished: Bool { !words.isEmpty && cursor >= words.count }

    /// Range of the word to read next.
    var currentRange: NSRange? { cursor < words.count ? words[cursor].range : nil }

    /// UTF-16 length of the text that has been read.
    var readEnd: Int {
        guard cursor > 0 else { return 0 }
        return NSMaxRange(words[min(cursor, words.count) - 1].range)
    }

    // MARK: Speech

    /// Feeds the full transcript so far for this session. Returns true if the position moved.
    /// With `moving: false` (nobody is speaking) the words are noted but the position stays put.
    @discardableResult
    mutating func consume(transcript: String, moving: Bool = true) -> Bool {
        let tokens = Self.tokenizeSpeech(transcript)
        // The recogniser sometimes starts its transcript over after a pause.
        if tokens.count < consumed / 2 { consumed = 0 }
        // It also keeps revising earlier words (merging, splitting) after the reader has stopped.
        // Only words beyond the longest transcript so far are new speech.
        guard tokens.count > consumed else { return false }
        guard moving else {
            consumed = tokens.count
            return false
        }
        let before = cursor
        for token in tokens[consumed...] { advance(token) }
        consumed = tokens.count
        return cursor != before
    }

    private mutating func advance(_ token: String) {
        let hit = nearMatch(token)
        if let hit {
            cursor = hit + 1
            skipDirections()
        }
        recent.append((token, hit != nil))
        if recent.count > Self.phraseLength { recent.removeFirst() }

        // Mostly misses: the reader is somewhere else. Look for the phrase in the whole script.
        guard recent.count == Self.phraseLength, recent.filter(\.hit).count < 2 else { return }
        if let index = phraseMatch(recent.map(\.token)) {
            cursor = index
            skipDirections()
            recent = []
        }
    }

    private func nearMatch(_ token: String) -> Int? {
        var distance = 0
        var index = cursor
        while index < words.count, distance < Self.nearWindow {
            let word = words[index]
            if !word.isDirection {
                // Short words ("the", "we") only count when they are next,
                // otherwise they would drag the position forward.
                let allowed = distance == 0 || (distance == 1 && token.count >= 3) || token.count >= 5
                if allowed, Self.similar(word.norm, token) { return index }
                distance += 1
            }
            index += 1
        }
        return nil
    }

    /// Finds the phrase anywhere in the script; returns the index after it, nearest to the cursor.
    private func phraseMatch(_ phrase: [String]) -> Int? {
        guard phrase.joined().count >= 10 else { return nil }
        let spoken = words.indices.filter { !words[$0].isDirection }
        guard spoken.count >= phrase.count else { return nil }
        var best: (end: Int, distance: Int)?
        for start in 0...(spoken.count - phrase.count) {
            let matches = phrase.indices.allSatisfy { Self.similar(words[spoken[start + $0]].norm, phrase[$0]) }
            guard matches else { continue }
            let end = spoken[start + phrase.count - 1] + 1
            let distance = abs(end - cursor)
            if best == nil || distance < best!.distance { best = (end, distance) }
        }
        return best?.end
    }

    private mutating func skipDirections() {
        while cursor < words.count, words[cursor].isDirection { cursor += 1 }
    }

    /// True when most of `text` is simply the script being read aloud.
    func isReading(_ text: String) -> Bool {
        let tokens = Self.tokenizeSpeech(text)
        guard tokens.count >= 3 else { return false }
        let norms = words.filter { !$0.isDirection }.map(\.norm)
        guard norms.count >= 3 else { return false }
        var trigrams = Set<String>()
        for i in 0...(norms.count - 3) { trigrams.insert(norms[i...(i + 2)].joined(separator: " ")) }
        let total = tokens.count - 2
        let hits = (0..<total).filter { trigrams.contains(tokens[$0...($0 + 2)].joined(separator: " ")) }.count
        return Double(hits) / Double(total) >= 0.5
    }

    // MARK: Text helpers

    static func tokenizeScript(_ text: String) -> [Word] {
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        let directions = directionRanges(in: text)
        var result: [Word] = []
        ns.enumerateSubstrings(in: full, options: [.byWords]) { substring, range, _, _ in
            let norm = normalize(substring ?? "")
            guard !norm.isEmpty else { return }
            let inside = directions.contains { NSIntersectionRange($0, range).length > 0 }
            result.append(Word(norm: norm, range: range, isDirection: inside))
        }
        return result
    }

    static func tokenizeSpeech(_ text: String) -> [String] {
        var result: [String] = []
        let ns = text as NSString
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: [.byWords]) { substring, _, _, _ in
            let norm = normalize(substring ?? "")
            if !norm.isEmpty { result.append(norm) }
        }
        return result
    }

    static func directionRanges(in text: String) -> [NSRange] {
        guard let regex = try? NSRegularExpression(pattern: "\\[[^\\]\\n]*\\]") else { return [] }
        return regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).map(\.range)
    }

    static func normalize(_ s: String) -> String {
        String(s.lowercased().folding(options: .diacriticInsensitive, locale: nil).filter { $0.isLetter || $0.isNumber })
    }

    static func similar(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard min(a.count, b.count) >= 4 else { return false }
        if a.hasPrefix(b) || b.hasPrefix(a) { return true }
        return withinOneEdit(Array(a), Array(b))
    }

    private static func withinOneEdit(_ a: [Character], _ b: [Character]) -> Bool {
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        guard long.count - short.count <= 1 else { return false }
        var i = 0
        while i < short.count, short[i] == long[i] { i += 1 }
        if short.count == long.count { return short.dropFirst(i + 1).elementsEqual(long.dropFirst(i + 1)) }
        return short.dropFirst(i).elementsEqual(long.dropFirst(i + 1))
    }
}
