import Combine
import Foundation

struct ChatMessage: Identifiable, Equatable {
    enum Kind { case them, you, answer }

    enum AnswerState: Equatable {
        case queued, streaming, done
        case failed(String)
    }

    /// One utterance. Several in a row share a bubble.
    struct Part: Equatable {
        let key: String
        var text: String
        var isLive: Bool
        var started: Date
        var updated: Date
        /// Stays the same in saved conversations.
        var uid = UUID().uuidString
    }

    /// Where an answer's question came from.
    enum Request: Equatable {
        /// Asked by the other side.
        case spoken
        case screen
        case typed
        case action(prompt: String, expand: Bool)
        /// The same question, explained another way.
        case again(prompt: String)
        case captures(batch: UUID, count: Int)
        /// Mock interviews: checks what you said.
        case review(Review)

        var isReview: Bool { if case .review = self { true } else { false } }
        var byUser: Bool { self != .spoken && !isReview }
    }

    /// An answer you gave and how it was challenged.
    struct Review: Equatable {
        var question: String
        var suggested: String
        var said: String
        var challenge: String
        var secondTry = false
    }

    enum Verdict: String { case defend, clarify, correct }

    enum Diagram: Equatable {
        case drawing(title: String)
        case ready(title: String, file: String)
        case failed
    }

    var id: Int
    let kind: Kind
    var parts: [Part] = []

    // Answers only.
    var question = ""
    var request = Request.spoken
    /// As shown; `markdown` is what the AI wrote.
    var text = ""
    var spans: [AnswerText.Span] = []
    var markdown = ""
    var confidence: Double?
    var diagram: Diagram?
    var time = Date()
    var uid = UUID().uuidString
    var state: AnswerState = .queued

    // Mock interviews only.
    /// What you really said while reading this answer.
    var spoken: [Part] = []
    var verdict: Verdict?
    /// Out of sight while you answer again from memory.
    var isCovered = false

    var isLive: Bool { parts.last?.isLive ?? false }
    var fullText: String { kind == .answer ? text : parts.map(\.text).joined(separator: kind == .you ? " " : "\n") }
}

/// Who said what, and which questions still need an answer.
/// No audio, network or UI. Main thread only.
final class Conversation: ObservableObject {
    @Published private(set) var messages: [ChatMessage] = []
    /// Something you said is complete. It may still turn out to be an echo; see `stillYours`.
    var onYouSaid: ((_ key: String, _ text: String) -> Void)?
    /// Every new piece of speech, for captions and for starting while you still talk.
    var onSpeech: ((_ kind: ChatMessage.Kind, _ key: String, _ text: String, _ ended: Bool) -> Void)?

    /// Asks the AI; answers come back through `answerText` and `answerEnded`.
    var ask: ((ChatMessage) -> Void)?
    /// Answer questions as soon as they are heard.
    var autoAnswer = true
    /// Questions with fewer words are shown but not answered.
    var minimumWords = 7
    /// Mock interviews: keeps what you say and checks it when it is challenged.
    var practice = false {
        didSet { if !practice { stopRetry() } }
    }
    /// The correction being answered again, and since when.
    @Published private(set) var retrying: (id: Int, since: Date)?

    /// Utterances in one left bubble before a new one starts.
    static let foldLimit = 10
    /// Your own words stay in one bubble across pauses shorter than this.
    static let mergeGap: TimeInterval = 4
    /// A question often comes in two sentences; wait this long for the rest.
    var questionDelay: TimeInterval = 1.2
    static let turnDelay: TimeInterval = 0.2

    private var nextID = 1
    private var queue: [Int] = []
    private var streamingID: Int?
    private var scanned: [String: Int] = [:]
    private var pendingQuestion: (text: String, anchor: Int, since: Date)?
    private var questionWork: DispatchWorkItem?
    private var phrases: [Int: (length: Int, value: Phrases)] = [:]

    // MARK: Speech

    func heard(_ kind: ChatMessage.Kind, key: String, text raw: String, ended: Bool, segmentFinal: Bool, turnOver: Bool = false, now: Date = Date()) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if kind == .you {
            if practice { forgetSpoken(key: key) }
            if hides(text, key: key, ended: ended, now: now) {
                remove(kind, key: key)
                return
            }
        }
        upsert(kind, key: key, text: text, ended: ended, now: now)
        onSpeech?(kind, key, text, ended)
        if kind == .you, ended { onYouSaid?(key, text) }
        if kind == .them {
            dropEchoes(now: now)
            if autoAnswer, segmentFinal || ended { scanForQuestions(key: key, text: text, ended: ended, now: now) }
            if pendingQuestion != nil { scheduleQuestion(turnOver: turnOver, now: now) }
        }
    }

    /// False once the words turned out to be this Mac's own sound.
    func stillYours(_ key: String) -> Bool {
        messages.suffix(30).contains { $0.kind == .you && $0.parts.contains { $0.key == key } }
    }

    /// The connection dropped: nothing is being said any more, and utterance ids start over.
    func closeLiveMessages() {
        for i in messages.indices where messages[i].isLive {
            messages[i].parts[messages[i].parts.count - 1].isLive = false
        }
        scanned = [:]
    }

    private func upsert(_ kind: ChatMessage.Kind, key: String, text: String, ended: Bool, now: Date) {
        for i in messages.indices.suffix(30).reversed() where messages[i].kind == kind {
            if let p = messages[i].parts.lastIndex(where: { $0.key == key }) {
                messages[i].parts[p].text = text
                messages[i].parts[p].isLive = !ended
                messages[i].parts[p].updated = now
                return
            }
        }
        let part = ChatMessage.Part(key: key, text: text, isLive: !ended, started: now, updated: now)
        if let last = messages.indices.last, messages[last].kind == kind, let previous = messages[last].parts.last,
           kind == .them ? messages[last].parts.count < Self.foldLimit : now.timeIntervalSince(previous.updated) < Self.mergeGap {
            messages[last].parts.append(part)
        } else {
            messages.append(ChatMessage(id: takeID(), kind: kind, parts: [part]))
        }
    }

    private func remove(_ kind: ChatMessage.Kind, key: String) {
        guard let i = messages.lastIndex(where: { $0.kind == kind && $0.parts.contains { $0.key == key } }) else { return }
        messages[i].parts.removeAll { $0.key == key }
        if messages[i].parts.isEmpty { messages.remove(at: i) }
    }

    private func takeID() -> Int {
        defer { nextID += 1 }
        return nextID
    }

    // MARK: What not to show as "you"

    /// The computer's own sound coming back through the mic, or a practice answer read aloud.
    private func hides(_ text: String, key: String, ended: Bool, now: Date) -> Bool {
        let tokens = ScriptMatcher.tokenizeSpeech(text)
        let shown = messages.last { $0.kind == .you && $0.parts.contains { $0.key == key } } != nil
        if tokens.count < 3 {
            if echoes(tokens, started: now, now: now) { return true }
            // Too short to tell yet; the rest is on its way.
            return !ended && !shown && messages.last?.kind == .them
        }
        // Mock interviews: reading a suggested answer aloud counts as giving it.
        if practice, let answer = messages.reversed().lazy.filter({ $0.kind == .answer && !$0.text.isEmpty && !$0.isCovered })
            .prefix(5).first(where: { phrases(for: $0).overlap(tokens) >= 0.5 }) {
            keepSpoken(text, key: key, ended: ended, in: answer.id, now: now)
            return true
        }
        let started = messages.reversed().lazy.flatMap(\.parts).first { $0.key == key }?.started ?? now
        return echoes(tokens, started: started, now: now)
    }

    private func echoes(_ tokens: [String], started: Date, now: Date) -> Bool {
        let recent = messages.suffix(12).filter { $0.kind == .them }.flatMap(\.parts).filter {
            now.timeIntervalSince($0.updated) < 10 && started >= $0.started.addingTimeInterval(-2)
                && started <= $0.updated.addingTimeInterval(1.5)
        }
        guard !recent.isEmpty else { return false }
        let heard = Phrases(ScriptMatcher.tokenizeSpeech(recent.map(\.text).joined(separator: " ")))
        return tokens.count < 3 ? heard.containsRun(tokens) : heard.overlap(tokens) >= 0.7
    }

    /// The mic can be transcribed a moment before the computer's own audio.
    private func dropEchoes(now: Date) {
        let suspects = messages.suffix(6).filter { $0.kind == .you }.flatMap(\.parts)
            .filter { now.timeIntervalSince($0.updated) < 8 }
        for part in suspects where echoes(ScriptMatcher.tokenizeSpeech(part.text), started: part.started, now: now) {
            remove(.you, key: part.key)
        }
    }

    private func phrases(for answer: ChatMessage) -> Phrases {
        let length = answer.text.utf16.count
        if let cached = phrases[answer.id], cached.length == length { return cached.value }
        let value = Phrases(ScriptMatcher.tokenizeSpeech(answer.text))
        phrases[answer.id] = (length, value)
        return value
    }

    // MARK: Questions

    private func scanForQuestions(key: String, text: String, ended: Bool, now: Date) {
        let done = min(scanned[key] ?? 0, text.count)
        let (sentences, used) = Self.sentences(in: String(text.dropFirst(done)), includeTail: ended)
        scanned[key] = done + used
        if ended { scanned[key] = nil }
        let questions = sentences.filter { Self.isQuestion($0) || practice && Self.isChallenge($0) }
        guard !questions.isEmpty,
              let anchor = messages.last(where: { $0.kind == .them && $0.parts.contains { $0.key == key } })?.id else { return }
        let added = questions.joined(separator: " ")
        if let pending = pendingQuestion {
            pendingQuestion = (pending.text + " " + added, anchor, pending.since)
        } else {
            pendingQuestion = (added, anchor, now)
        }
    }

    /// Waits a moment for the rest of a question, then asks it. When the transcriber itself
    /// says the speaker has finished, a question that is long enough goes almost at once.
    private func scheduleQuestion(turnOver: Bool, now: Date) {
        guard let pending = pendingQuestion else { return }
        let complete = turnOver && (pending.text.split(whereSeparator: \.isWhitespace).count >= minimumWords
            || practice && Self.isChallenge(pending.text))
        questionWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flushQuestion() }
        questionWork = work
        // Never hold a question back for more than a few seconds of further talk.
        let left = max(0, 5 - now.timeIntervalSince(pending.since))
        DispatchQueue.main.asyncAfter(deadline: .now() + min(complete ? Self.turnDelay : questionDelay, left), execute: work)
    }

    private func flushQuestion() {
        guard let pending = pendingQuestion else { return }
        pendingQuestion = nil
        if practice, Self.isChallenge(pending.text), let review = review(of: pending.text) {
            addAnswer(question: pending.text, after: pending.anchor, request: .review(review))
            return
        }
        // Counted after waiting for the rest, so a question in two halves counts as one.
        guard pending.text.split(whereSeparator: \.isWhitespace).count >= minimumWords else { return }
        let norm = ScriptMatcher.tokenizeSpeech(pending.text)
        let repeated = messages.suffix(12).contains {
            guard $0.kind == .answer else { return false }
            if case .failed = $0.state { return false }
            return ScriptMatcher.tokenizeSpeech($0.question) == norm
        }
        guard !repeated else { return }
        addAnswer(question: pending.text, after: pending.anchor, request: .spoken)
    }

    /// Splits off finished sentences; returns them and how many characters they used.
    static func sentences(in text: String, includeTail: Bool) -> ([String], Int) {
        var result: [String] = [], current = "", used = 0
        let chars = Array(text)
        for (i, c) in chars.enumerated() {
            current.append(c)
            let boundary = i + 1 == chars.count || chars[i + 1].isWhitespace
            if ".?!".contains(c), boundary {
                result.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
                current = ""
                used = i + 1
            }
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if includeTail {
            if !tail.isEmpty { result.append(tail) }
            used = chars.count
        }
        return (result, used)
    }

    static func isQuestion(_ sentence: String) -> Bool {
        let words = ScriptMatcher.tokenizeSpeech(sentence)
        guard words.count >= 2 else { return false }
        let openers: Set<String> = ["what", "whats", "why", "how", "when", "where", "who", "which"]
        // "right?", "you know?" and the like are not questions to answer.
        if sentence.contains("?") { return words.count >= 3 || openers.contains(words[0]) }
        guard words.count >= 3 else { return false }
        let start = words.prefix(3).joined(separator: " ")
        return ["tell me", "explain ", "describe ", "walk me", "talk me", "can you", "could you", "would you",
                "give me an", "what is", "what are", "how do", "how does", "how would", "why do", "why is"]
            .contains { start.hasPrefix($0) }
    }

    // MARK: Mock interviews

    /// Someone doubting the last answer, however short: "Are you sure?", "Why not a heap?"
    /// Only used in mock interviews, once there is an answer to doubt.
    static func isChallenge(_ text: String) -> Bool {
        let words = ScriptMatcher.tokenizeSpeech(text)
        if words == ["why"] || words == ["really"] { return true }
        let said = " " + words.joined(separator: " ") + " "
        return [" are you sure ", " you sure ", " are you certain ", " are you confident ", " is that right ", " is that correct ",
                " is that true ", " is that really ", " is that the right ", " is that the best ", " really think ", " why not ",
                " why wouldnt ", " why didnt ", " what if ", " wouldnt that ", " wouldnt it ", " wouldnt you ", " isnt that ",
                " isnt it ", " doesnt that ", " doesnt it ", " i dont think ", " im not sure ", " i disagree ", " im not convinced ",
                " thats not right ", " thats not correct ", " thats wrong ", " that doesnt sound ", " that doesnt seem "]
            .contains { said.contains($0) }
    }

    /// Remembers words that were read aloud, which the chat itself doesn't show.
    /// The transcriber keeps revising an utterance, so the newest version replaces the last.
    private func keepSpoken(_ text: String, key: String, ended: Bool, in id: Int, now: Date) {
        guard let i = index(of: id) else { return }
        messages[i].spoken.append(ChatMessage.Part(key: key, text: text, isLive: !ended, started: now, updated: now))
    }

    /// Drops an earlier version of an utterance that is about to be heard again.
    /// It may turn out to be your own words after all, and then it gets a bubble.
    private func forgetSpoken(key: String) {
        for i in messages.indices.suffix(30) where messages[i].spoken.contains(where: { $0.key == key }) {
            messages[i].spoken.removeAll { $0.key == key }
        }
    }

    /// Everything you said in reply to an answer's question, read aloud or in your own words.
    /// Goes up to the next answer, so older replies don't mix in.
    func said(for answer: ChatMessage) -> String {
        let next = messages.filter { $0.kind == .answer && $0.id > answer.id }.map(\.id).min() ?? .max
        let own = messages.filter { $0.kind == .you && $0.id > answer.id && $0.id < next }.flatMap(\.parts)
        return (answer.spoken + own).sorted { $0.started < $1.started }.map(\.text).joined(separator: " ")
    }

    /// What to check when someone doubts your last answer.
    /// Nil if you haven't answered anything yet: then it is an ordinary question.
    private func review(of challenge: String) -> ChatMessage.Review? {
        let answers = messages.filter { $0.kind == .answer && $0.state == .done && !$0.text.isEmpty }.sorted { $0.id > $1.id }
        for answer in answers.prefix(3) {
            let said = said(for: answer)
            guard !said.isEmpty else { continue }
            var question = answer.question
            if case .review(let earlier) = answer.request { question = earlier.question + "\nThe interviewer then said: " + earlier.challenge }
            return ChatMessage.Review(question: question, suggested: answer.markdown, said: said, challenge: challenge)
        }
        return nil
    }

    /// Stores how a challenged answer was judged.
    /// The verdict decides the tile's colour, heading and button.
    func setVerdict(_ id: Int, _ verdict: ChatMessage.Verdict) {
        if let i = index(of: id) { messages[i].verdict = verdict }
    }

    /// Covers every answer so you can try again from memory.
    /// Only a correction can be retried; speech from now on counts as the second try.
    func startRetry(_ id: Int, now: Date = Date()) {
        guard practice, let i = index(of: id), messages[i].verdict == .correct else { return }
        for k in messages.indices where messages[k].kind == .answer {
            messages[k].isCovered = true
        }
        retrying = (id, now)
    }

    /// Sends the second try to be checked and uncovers the answers.
    /// Returns false, and changes nothing, if nothing has been said yet.
    @discardableResult func checkRetry() -> Bool {
        guard let retry = retrying, let i = index(of: retry.id), case .review(let first) = messages[i].request else { return false }
        let said = messages.filter { $0.kind == .you }.flatMap(\.parts).filter { $0.started >= retry.since }
            .map(\.text).joined(separator: " ")
        guard !said.isEmpty else { return false }
        let suggested = messages[i].markdown + "\n\n" + first.suggested
        stopRetry()
        addAnswer(question: "Second try", after: nil, request: .review(ChatMessage.Review(
            question: first.question, suggested: suggested, said: said, challenge: first.challenge, secondTry: true)))
        return true
    }

    /// Ends a second try and uncovers the answers.
    /// Also runs when the chat is cleared or the mode changes, so nothing stays hidden.
    private func stopRetry() {
        guard retrying != nil else { return }
        retrying = nil
        for i in messages.indices where messages[i].isCovered { messages[i].isCovered = false }
    }

    // MARK: Answers

    /// The capture button: answers what is on screen, before anything still waiting.
    func answerFromScreen() {
        let heard = messages.suffix(6).last { $0.kind == .them }?.fullText ?? ""
        let question = Self.sentences(in: heard, includeTail: true).0.last(where: Self.isQuestion)
        add(question: question ?? "What is the answer based on the screen?", request: .screen)
    }

    /// Something you asked for: goes before anything still waiting.
    func add(question: String, request: ChatMessage.Request) {
        addAnswer(question: question, after: nil, request: request)
    }

    private func addAnswer(question: String, after anchor: Int?, request: ChatMessage.Request) {
        let message = ChatMessage(id: takeID(), kind: .answer, question: question, request: request)
        let urgent = request.byUser || request.isReview
        let place = anchor.flatMap { id in messages.firstIndex { $0.id == id } }.map { $0 + 1 } ?? messages.count
        // Answers to the same bubble stay in the order they were asked.
        var index = place
        while anchor != nil, index < messages.count, messages[index].kind == .answer { index += 1 }
        messages.insert(message, at: index)
        queue.insert(message.id, at: urgent ? 0 : queue.count)
        startNext()
    }

    func retry(_ id: Int) {
        guard let i = index(of: id), case .failed = messages[i].state else { return }
        messages[i].state = .queued
        messages[i].text = ""
        messages[i].spans = []
        messages[i].markdown = ""
        messages[i].diagram = nil
        messages[i].confidence = nil
        messages[i].verdict = nil
        queue.append(id)
        startNext()
    }

    private func startNext() {
        guard streamingID == nil, !queue.isEmpty else { return }
        let next = queue.removeFirst()
        guard let i = index(of: next) else { return startNext() }
        streamingID = next
        messages[i].state = .streaming
        ask?(messages[i])
    }

    func answerText(_ id: Int, _ text: String, spans: [AnswerText.Span] = [], markdown: String? = nil) {
        guard let i = index(of: id), messages[i].text != text || messages[i].spans != spans else { return }
        messages[i].text = text
        messages[i].spans = spans
        messages[i].markdown = markdown ?? text
    }

    func setDiagram(_ id: Int, _ diagram: ChatMessage.Diagram) {
        if let i = index(of: id) { messages[i].diagram = diagram }
    }

    func setConfidence(_ id: Int, _ value: Double) {
        if let i = index(of: id) { messages[i].confidence = value }
    }

    /// The answer whose words are coming in.
    var streamingAnswer: Int? { streamingID }

    /// Keeps what has arrived so far and moves on.
    func stopAnswer() {
        guard let id = streamingID, let i = index(of: id) else { return }
        answerEnded(id, error: messages[i].text.isEmpty ? "Stopped" : nil)
    }

    /// The newest finished answer.
    var lastAnswer: ChatMessage? {
        messages.filter { $0.kind == .answer && $0.state == .done && !$0.text.isEmpty }.max { $0.id < $1.id }
    }

    /// The question asked last, answered or not.
    var lastAsked: ChatMessage? { messages.filter { $0.kind == .answer }.max { $0.id < $1.id } }

    func answerEnded(_ id: Int, error: String?) {
        if let i = index(of: id) {
            messages[i].state = error.map { .failed($0) } ?? .done
        }
        if streamingID == id { streamingID = nil }
        startNext()
    }

    /// Earlier questions and answers, so follow-ups make sense.
    func history(before id: Int) -> [[String: String]] {
        messages.filter { $0.kind == .answer && $0.id < id && $0.state == .done && !$0.text.isEmpty }.suffix(6).flatMap {
            // In a mock interview, follow-ups build on what you said, not on what was suggested.
            let said = practice ? said(for: $0) : ""
            return [["role": "user", "content": $0.question],
                    ["role": "assistant", "content": String((said.isEmpty ? $0.markdown : said).prefix(3000))]]
        }
    }

    var transcript: String {
        messages.filter { $0.kind != .answer }.suffix(20)
            .map { ($0.kind == .them ? "Them: " : "Me: ") + $0.fullText }.joined(separator: "\n")
    }

    private func index(of id: Int) -> Int? { messages.lastIndex { $0.id == id } }

    // MARK: Clearing

    private var cleared: [ChatMessage] = []
    var canUndoClear: Bool { !cleared.isEmpty }

    func clear() {
        questionWork?.cancel()
        pendingQuestion = nil
        stopRetry()
        cleared = messages.filter { $0.kind != .answer || $0.state == .done }
        queue = []
        streamingID = nil
        messages = []
        retrying = nil
        phrases = [:]
        scanned = [:]
    }

    func undoClear() {
        messages = cleared + messages
        cleared = []
    }

    func forgetCleared() { cleared = [] }

    /// Puts a saved conversation back, before anything said since.
    func restore(_ saved: [ChatMessage]) {
        let numbered = saved.map { message in
            var copy = message
            copy.id = takeID()
            return copy
        }
        messages = numbered + messages
    }
}

/// Three-word runs of a text, to tell whether someone is saying it.
struct Phrases {
    private let joined: String
    private let runs: Set<String>

    init(_ tokens: [String]) {
        joined = " " + tokens.joined(separator: " ") + " "
        var set = Set<String>()
        if tokens.count >= 3 {
            for i in 0...(tokens.count - 3) { set.insert(tokens[i...(i + 2)].joined(separator: " ")) }
        }
        runs = set
    }

    func containsRun(_ tokens: [String]) -> Bool {
        !tokens.isEmpty && joined.contains(" " + tokens.joined(separator: " ") + " ")
    }

    func overlap(_ tokens: [String]) -> Double {
        guard tokens.count >= 3, !runs.isEmpty else { return 0 }
        let total = tokens.count - 2
        let hits = (0..<total).filter { runs.contains(tokens[$0...($0 + 2)].joined(separator: " ")) }.count
        return Double(hits) / Double(total)
    }
}
