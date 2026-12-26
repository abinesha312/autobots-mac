import AppKit
import Combine
import Foundation

/// One thing shown on the Agent tab.
struct AgentItem: Identifiable {
    struct Step: Identifiable {
        var id: Int
        var what: String
        var place: String
        var state = ""
        var note = ""
    }

    struct Tool {
        var name: String
        var title: String
        var command = ""
        var output = ""
        var diff = ""
        /// Nil while it runs.
        var ok: Bool?
        var seconds: Double?
    }

    struct Approval {
        var title: String
        var detail: String
        var answer: Bool?
    }

    struct Result {
        var task: String
        var ok: Bool
        var stopped: Bool
        var isAnswer: Bool
        var summary: String
        var how: String
        var missing: [String]
        var files: [String]
        var tokens: Int
        var seconds: Int
        var undone: String?
    }

    enum Content {
        case request(String, pictures: Int)
        case plan(title: String, steps: [Step], checks: [String])
        case say(String)
        case tool(Tool)
        case approval(Approval)
        case question(String)
        case check(ok: Bool, missing: [String])
        case result(Result)
        case problem(String)
    }

    let id: String
    var content: Content
}

/// What you say to the agent, what it does and what it asks. Main thread only.
final class AgentStore: ObservableObject {
    weak var owner: AppModel?

    @Published private(set) var items: [AgentItem] = []
    @Published private(set) var isRunning = false
    @Published private(set) var status = ""
    @Published private(set) var isConnected = false
    @Published private(set) var project: URL?
    @Published private(set) var recentProjects: [URL] = []
    /// Screens that go with the next task.
    @Published private(set) var attachments: [PendingCapture] = []
    /// A task that waits for a project folder.
    @Published private(set) var waitingTask: String?
    @Published private(set) var needsAnswer = false

    /// Clear spoken instructions start tasks.
    @Published var listensForTasks = true { didSet { save() } }
    /// Off: files and commands only.
    @Published var usesOtherApps = true { didSet { save() } }
    @Published var escStops = true { didSet { save() } }
    /// Rules you always want followed.
    @Published var instructions = "" { didSet { save() } }
    /// How long the cursor takes to get somewhere, in seconds.
    @Published var glide = 0.3 { didSet { save() } }
    /// When it stops to ask you.
    @Published var asks = ScreenRules.Asks.serious { didSet { save() } }
    /// OpenAI's live voice, which also sees the screen.
    @Published var usesLive = true { didSet { save(); owner?.updateLive() } }
    @Published var speaksReplies = false { didSet { save(); live.restart() } }
    /// Costs about twice as much per token.
    @Published var fastest = false { didSet { save() } }
    /// What you are saying right now, and what the voice says.
    @Published private(set) var hearing = ""
    @Published private(set) var saying = ""
    /// You moved the mouse or typed, so the agent waits.
    @Published private(set) var isPaused = false
    /// Typed words are being looked at.
    @Published private(set) var isSorting = false
    @Published private var dismissed: String?
    @Published var maxTurns = 60 { didSet { save() } }
    @Published var maxThousandTokens = 1500 { didSet { save() } }

    let live = LiveLink()
    /// Your words since the last request. Live gives them piece by piece.
    private var spoken = ""
    private var isDraft = false
    /// One task of a workflow, and who hears how it went.
    private var workflowTask: (key: String, text: String, yours: String, done: (Bool, String) -> Void)?
    private var outcome: (ok: Bool, note: String)?
    private var stepWriters: [String: ([String], String, String) -> Void] = [:]
    /// The workflow shows its own result, so single tasks don't.
    var inWorkflow = false { didSet { if !inWorkflow { dismissed = highlight?.id } } }
    private var draftKey = ""
    private var quietWork: DispatchWorkItem?
    private var reviews: [String: CheckedContinuation<Bool, Never>] = [:]
    private var captionsTo: (language: String, who: String)?
    private var captionWork: DispatchWorkItem?
    private var captionNumber = 0
    private var socket: URLSessionWebSocketTask?
    private var wanted = false
    private var taskID: String?
    private var approvals: [String: (Bool) -> Void] = [:]
    var sorting: [String: String] = [:]
    private var actions: [String: Task<Void, Never>] = [:]
    private let overlay = ScreenOverlay()
    private lazy var computer = ComputerControl(overlay: overlay, ask: { [weak self] in await self?.ask($0, detail: $1) ?? false },
                                                review: { [weak self] in await self?.review($0) ?? false },
                                                captions: { [weak self] in self?.setCaptions($0, language: $1, who: $2) },
                                                speed: { [weak self] in self?.glide ?? 0.3 },
                                                paused: { [weak self] in self?.isPaused = $0 },
                                                asks: { [weak self] in self?.asks ?? .serious })
    private var escMonitors: [Any] = []
    private var loading = true

    private enum Keys {
        static let project = "AgentProject", recent = "AgentRecentProjects", listens = "AgentListens"
        static let otherApps = "AgentUsesOtherApps", esc = "AgentEscStops", turns = "AgentMaxTurns", tokens = "AgentMaxTokens", rules = "AgentInstructions", glide = "AgentCursorSeconds", live = "AgentUsesLive", speaks = "AgentSpeaksAloud", fastest = "AgentFastest", asks = "AgentAsks"
    }

    init() {
        live.agent = self
        if isSelfTest { usesLive = CommandLine.arguments.contains("--live") }
        guard !isSelfTest else { return }
        let saved = UserDefaults.standard
        recentProjects = (saved.stringArray(forKey: Keys.recent) ?? []).map(URL.init(fileURLWithPath:)).filter(Self.exists)
        project = saved.string(forKey: Keys.project).map(URL.init(fileURLWithPath:)).flatMap { Self.exists($0) ? $0 : nil }
        listensForTasks = saved.object(forKey: Keys.listens) as? Bool ?? true
        usesOtherApps = saved.object(forKey: Keys.otherApps) as? Bool ?? true
        escStops = saved.object(forKey: Keys.esc) as? Bool ?? true
        maxTurns = saved.object(forKey: Keys.turns) as? Int ?? 60
        maxThousandTokens = saved.object(forKey: Keys.tokens) as? Int ?? 1500
        instructions = saved.string(forKey: Keys.rules) ?? ""
        glide = saved.object(forKey: Keys.glide) as? Double ?? 0.3
        usesLive = saved.object(forKey: Keys.live) as? Bool ?? true
        speaksReplies = saved.object(forKey: Keys.speaks) as? Bool ?? false
        fastest = saved.bool(forKey: Keys.fastest)
        asks = saved.string(forKey: Keys.asks).flatMap(ScreenRules.Asks.init) ?? .serious
        loading = false
    }

    private func save() {
        guard !loading, !isSelfTest else { return }
        let saved = UserDefaults.standard
        saved.set(project?.path, forKey: Keys.project)
        saved.set(recentProjects.map(\.path), forKey: Keys.recent)
        saved.set(listensForTasks, forKey: Keys.listens)
        saved.set(usesOtherApps, forKey: Keys.otherApps)
        saved.set(escStops, forKey: Keys.esc)
        saved.set(instructions, forKey: Keys.rules)
        saved.set(glide, forKey: Keys.glide)
        saved.set(usesLive, forKey: Keys.live)
        saved.set(speaksReplies, forKey: Keys.speaks)
        saved.set(fastest, forKey: Keys.fastest)
        saved.set(asks.rawValue, forKey: Keys.asks)
        saved.set(maxTurns, forKey: Keys.turns)
        saved.set(maxThousandTokens, forKey: Keys.tokens)
    }

    private static func exists(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
    }

    // MARK: Project

    /// Makes a folder the project, and starts a task that was waiting for one.
    func use(project url: URL) {
        guard !isRunning else { owner?.show(notice: "Stop the task before changing the project"); return }
        project = url
        recentProjects = Array(([url] + recentProjects.filter { $0.path != url.path }).prefix(8))
        save()
        if let task = waitingTask {
            waitingTask = nil
            start(task)
        }
    }

    /// Asks for a folder. This app has no Dock icon, so it has to come forward for the dialog.
    func chooseProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use This Project"
        panel.message = "Autobots can change files in this folder only"
        panel.directoryURL = project?.deletingLastPathComponent()
        panel.level = .modalPanel
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url { use(project: url) }
    }

    /// Makes a new empty folder under "Autobots Projects" in the home folder.
    func newProject() {
        let base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Autobots Projects")
        let day = Date().formatted(.iso8601.year().month().day())
        var url = base.appendingPathComponent("Project \(day)"), number = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = base.appendingPathComponent("Project \(day) \(number)")
            number += 1
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            use(project: url)
        } catch { owner?.show(notice: "Couldn't make a new folder") }
    }

    func forgetWaitingTask() { waitingTask = nil }

    // MARK: Screens

    /// Adds the window in front to the next task.
    func attachScreen() {
        guard attachments.count < 4 else { owner?.show(notice: "Four screens at most: send them, or remove one"); return }
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess(), let context = owner?.captureContext?() else {
            owner?.show(notice: "Allow Screen Recording in System Settings, then reopen the app")
            return
        }
        Task { @MainActor in
            do {
                attachments.append(try await LiveAnswerService.pendingCapture(context))
                owner?.show(notice: "Added: this screen goes with your next task")
            } catch { owner?.show(notice: "Couldn't capture the screen") }
        }
    }

    func removeAttachment(_ id: UUID) { attachments.removeAll { $0.id == id } }

    // MARK: Giving work

    /// Typed words: a new task, or something to add to the running one.
    func submit(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if SpokenCommand.isQuit(text) { stop(); return NSApp.terminate(nil) }
        if isDraft { return commit(text) }
        if isRunning {
            if SpokenCommand.isStop(text) { return stop() }
            add(.request(text, pictures: 0))
            Task { @MainActor in computer.request += " " + text }
            send(["type": "say", "text": text])
        } else {
            guard isConnected else {
                owner?.show(notice: "Not connected yet. Try again in a moment.")
                return connect()
            }
            begin(text)
        }
    }

    /// Starts work on the screen at once. Only words that sound like coding are sorted by the AI first.
    private func begin(_ text: String) {
        guard usesOtherApps, !SpokenCommand.mayBeCoding(text) else {
            isSorting = true
            return sort(UUID().uuidString, text, typed: true)
        }
        start(text, onScreen: true)
    }

    // MARK: Workflows

    /// Runs one task of a workflow and reports whether it worked. Coding is sorted from screen work as usual.
    func runTask(_ text: String, yours: String, done: @escaping (Bool, String) -> Void) {
        workflowTask = (UUID().uuidString, text, yours, done)
        outcome = nil
        guard isConnected else { return endWorkflowTask(false, "The agent isn't connected.") }
        if isDraft { dropDraft() }
        guard !isRunning, let key = workflowTask?.key else { return endWorkflowTask(false, "Another task was running.") }
        guard usesOtherApps, !SpokenCommand.mayBeCoding(yours) else {
            isSorting = true
            return sort(key, yours.isEmpty ? text : yours, typed: true)
        }
        startWorkflowTask(onScreen: true)
    }

    private func startWorkflowTask(onScreen: Bool) {
        guard let text = workflowTask?.text else { return }
        guard (onScreen && usesOtherApps) || project.map(Self.exists) == true else {
            return endWorkflowTask(false, "This needs a project folder. Choose one on the Home page.")
        }
        start(text, onScreen: onScreen)
        if !isRunning { endWorkflowTask(false, "It couldn't start.") }
    }

    private func endWorkflowTask(_ ok: Bool, _ note: String) {
        guard let task = workflowTask else { return }
        workflowTask = nil
        sorting[task.key] = nil
        isSorting = false
        DispatchQueue.main.async { task.done(ok, note) }
    }

    /// Asks the AI to write a task as steps. Answers with the steps, when it is done, and an error if there was one.
    func writeSteps(_ text: String, done: @escaping ([String], String, String) -> Void) {
        guard isConnected else { return done([], "", "Not connected yet. Try again in a moment.") }
        let id = UUID().uuidString
        stepWriters[id] = done
        Task { @MainActor in
            var message: [String: Any] = ["type": "steps", "id": id, "text": text]
            message.merge(await modelFields()) { $1 }
            send(message)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in self?.stepWriters.removeValue(forKey: id)?([], "", "That took too long. Try again.") }
    }

    // MARK: Starting while you talk

    /// More of what you are saying. A clear beginning, such as "open Chrome and…", already starts:
    /// until you finish, only opening and looking are allowed.
    private func hearing(_ text: String, key: String) {
        hearing = String(text.suffix(200))
        if isDraft {
            guard key == draftKey else { return }
            Task { @MainActor in computer.request = text }
            return send(["type": "words", "text": text])
        }
        guard !isRunning, listensForTasks, usesOtherApps, isConnected, SpokenCommand.isBeginning(text), !SpokenCommand.mayBeCoding(text) else { return }
        draftKey = key
        start(text, onScreen: true, draft: true)
    }

    /// You finished the sentence that a draft began with.
    private func commit(_ text: String) {
        guard isDraft else { return }
        isDraft = false
        Task { @MainActor in computer.request = text; computer.isDraft = false }
        add(.request(text, pictures: 0))
        send(["type": "commit", "text": text])
    }

    /// Ends a draft that turned out to be plain talk or coding.
    private func dropDraft() {
        guard isDraft else { return }
        send(["type": "stop"])
    }

    /// One piece of your words from the live conversation.
    private func liveWords(_ piece: String) {
        live.wordsHeard()
        if spoken.isEmpty { saying = "" }
        spoken += piece
        let text = spoken.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: #"\s+([.,?!])"#, with: "$1", options: .regularExpression)
        if isRunning, !isDraft, SpokenCommand.isStop(text) {
            spoken = ""
            owner?.show(notice: "Stopped")
            return stop()
        }
        hearing(text, key: "live")
        // Words that lead to nothing are forgotten after a pause.
        quietWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.spoken = ""; self?.hearing = "" }
        quietWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }

    /// The live voice hands over what you just asked. Its words run a little behind, so they get a moment to arrive.
    private func liveDelegate() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            let text = self.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            self.spoken = ""
            self.hearing = ""
            guard !text.isEmpty else { return }
            if self.isDraft, SpokenCommand.mayBeCoding(text) {
                self.waitingForDraft = text
                return self.dropDraft()
            }
            self.submit(text)
        }
    }

    // MARK: Captions

    /// Live captions over the screen, in the spoken or another language.
    private func setCaptions(_ on: Bool, language: String, who: String) {
        captionsTo = on ? (language, who) : nil
        owner?.liveService.setSpeaker(on && who != "user")
        captionWork?.cancel()
        Task { @MainActor in overlay.caption(on ? "Captions are on" : nil) { [weak self] in
            self?.captionsTo = nil
            self?.owner?.liveService.setSpeaker(false)
        } }
    }

    private func caption(_ kind: ChatMessage.Kind, _ text: String, ended: Bool) {
        guard let captionsTo, captionsTo.who == "both" || (captionsTo.who == "user") == (kind == .you) else { return }
        let recent = String(text.suffix(180))
        guard !captionsTo.language.isEmpty else { Task { @MainActor in overlay.caption(recent) }; return }
        captionWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.captionNumber += 1
            let number = self.captionNumber
            Task { @MainActor in
                var message: [String: Any] = ["type": "translate", "id": "\(number)", "text": recent, "to": captionsTo.language]
                message.merge(await self.modelFields(onScreen: false)) { $1 }
                self.send(message)
            }
        }
        captionWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (ended ? 0 : 0.35), execute: work)
    }

    /// The backend's careful look at one press. Without a connection the answer is no, so you are asked.
    @MainActor private func review(_ action: String) async -> Bool {
        guard isConnected else { return false }
        let id = UUID().uuidString
        return await withCheckedContinuation { continuation in
            reviews[id] = continuation
            send(["type": "review", "id": id, "action": action])
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in self?.reviews.removeValue(forKey: id)?.resume(returning: false) }
        }
    }

    /// Asks the AI what kind of work this is: on the screen, in a project, or none at all.
    private func sort(_ key: String, _ text: String, typed: Bool) {
        sorting[key] = text
        Task { @MainActor in
            var message: [String: Any] = ["type": "hear", "id": key, "text": text, "typed": typed,
                                          "recent": owner?.conversation.transcript.suffix(1500).description ?? ""]
            message.merge(await modelFields()) { $1 }
            send(message)
        }
    }

    // MARK: The small panel

    /// The one entry that needs you, or nil. Work that went well shows nothing.
    var highlight: AgentItem? {
        if let open = items.last(where: { approvals[$0.id] != nil }) { return open }
        guard let start = items.lastIndex(where: { if case .request = $0.content { true } else { false } }) else { return nil }
        let recent = items[start...]
        guard let last = recent.last(where: { item in
            switch item.content {
            case .question: needsAnswer
            case .problem where inWorkflow, .result where inWorkflow: false
            case .problem: true
            case .result(let result): !result.stopped && (!result.ok || !Self.acted(recent))
            default: false
            }
        }), last.id != dismissed else { return nil }
        return last
    }

    /// True when something was done on the screen. Otherwise the words are the answer, as in coding or "what is this?".
    private static func acted(_ items: ArraySlice<AgentItem>) -> Bool {
        items.contains { if case .tool(let tool) = $0.content { tool.ok == true && ["open_app", "open_url", "click", "drag", "type_text", "press_key", "scroll", "draw", "captions"].contains(tool.name) } else { false } }
    }

    var canDismiss: Bool { approvals.isEmpty && !needsAnswer }
    func dismiss() { dismissed = highlight?.id }

    func clearDrawings() { Task { @MainActor in overlay.draw([]) } }
    /// The agent's cursor stays on the screen for as long as Autobots is on.
    func showCursor(_ on: Bool) { Task { @MainActor in on ? overlay.showCursor() : overlay.hideCursor() } }
    @MainActor var cursorPlace: CGPoint? { overlay.cursor }
    func setHidden(_ hidden: Bool) { Task { @MainActor in overlay.isHiddenFromSharing = hidden } }

    /// Work on the screen needs no project; the backend still wants a folder, so it gets an empty one.
    private static func scratch() -> URL {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Autobots Projects/Desktop")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A request that waits until its draft has ended.
    private var waitingForDraft: String?

    /// Starts a task. Coding needs a project, so the task is kept until there is one.
    func start(_ text: String, onScreen: Bool = false, draft: Bool = false) {
        guard !isRunning else { return }
        let onScreen = onScreen && usesOtherApps
        guard let project = onScreen ? Self.scratch() : project, Self.exists(project) else {
            waitingTask = text
            owner?.showPanel()
            return
        }
        guard isConnected else {
            owner?.show(notice: "The agent isn't connected yet. Try again in a moment.")
            connect()
            return
        }
        let pictures = draft ? [] : attachments
        if !draft { attachments = [] }
        let context = background()
        isDraft = draft
        let front = NSWorkspace.shared.frontmostApplication
        let inWorkflow = workflowTask != nil, yours = workflowTask?.yours ?? text
        Task { @MainActor in computer.begin(yours, front: front, draft: draft) }
        if !draft { add(.request(text, pictures: pictures.count)) }
        isRunning = true
        status = "Starting"
        dismissed = nil
        clearDrawings()
        Task { @MainActor in
            var message: [String: Any] = [
                "type": "start", "text": text, "project": project.path, "context": context, "computer": usesOtherApps,
                "lane": onScreen ? "screen" : "project", "instructions": instructions, "max_calls": maxTurns, "max_tokens": maxThousandTokens * 1000,
                "draft": draft, "fastest": fastest, "asks": asks.rawValue, "workflow": inWorkflow
            ]
            message.merge(await modelFields(onScreen: onScreen)) { $1 }
            let key = await openAIKey()
            if !key.isEmpty { message["openai_key"] = key }
            let images = pictures.map(\.image)
            message["images"] = await Task.detached { images.compactMap { LiveAnswerService.png($0, longSide: 1600)?.base64EncodedString() } }.value
            guard isRunning else { return } // stopped before it began
            // The sentence went on while this was prepared.
            if draft, isDraft, !hearing.isEmpty { message["text"] = hearing }
            send(message)
            if draft, !isDraft, let request = computer.request.isEmpty ? nil : computer.request { send(["type": "commit", "text": request]) }
        }
    }

    func openAIKey() async -> String {
        guard let models = owner?.models else { return "" }
        return await Task.detached { models.key(for: "openai") }.value
    }

    /// The model you picked. With live on, work on the screen goes to the faster one made for it.
    private func modelFields(onScreen: Bool = false) async -> [String: Any] {
        guard let models = owner?.models else { return [:] }
        let fast = onScreen && live.state == .on
        let provider = fast ? "openai" : models.provider, model = fast ? "gpt-6.1-terra" : models.model
        return await Task.detached { AIModelStore.fields(provider: provider, model: model, store: models) }.value
    }

    /// Earlier tasks and recent talk, so "do the same for the other page" makes sense.
    private func background() -> String {
        var lines: [String] = []
        for item in items.suffix(80) {
            switch item.content {
            case .request(let text, _): lines.append("Earlier task: \(text)")
            case .result(let result): lines.append("Its result (\(result.ok ? "done" : "not finished")): \(result.summary.prefix(600))")
            default: break
            }
        }
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() { lines.append("App in front now: \(app.localizedName ?? "")") }
        let talk = owner?.conversation.transcript ?? ""
        return lines.suffix(9).joined(separator: "\n") + (talk.isEmpty ? "" : "\n\nConversation:\n" + talk.suffix(1800))
    }

    /// Ends the task at once. Files changed so far stay, and can be undone.
    func stop() {
        guard isRunning else { return endWorkflowTask(false, "You stopped it.") }
        status = "Stopping"
        cancelQuestions()
        send(["type": "stop"])
        if taskID == nil { ended() }
    }

    func undo(_ task: String) {
        send(["type": "undo", "task": task])
    }

    func clear() {
        guard !isRunning else { owner?.show(notice: "Stop the task first"); return }
        items = []
    }

    // MARK: Voice

    /// Something you said is complete. "Stop" works at once; the rest is sorted by the AI
    /// into tasks, changes and plain talk.
    func heard(key: String, text: String) {
        // With live on, its voice model decides what is meant for the agent.
        guard live.state != .on else { return }
        hearing = ""
        guard listensForTasks, isConnected, sorting[key] == nil else { return }
        if isRunning, SpokenCommand.isStop(text) {
            owner?.show(notice: "Stopped")
            return stop()
        }
        guard text.split(separator: " ").count > 1 || needsAnswer else { return }
        sorting[key] = text // so the same words aren't taken twice
        // The Mac's own sound can reach the mic before it is recognised as an echo.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            guard self.owner?.conversation.stillYours(key) == true else { return self.sorting[key] = nil }
            if self.needsAnswer, self.isRunning {
                self.sorting[key] = nil
                self.add(.request(text, pictures: 0))
                return self.send(["type": "say", "text": text])
            }
            if self.isDraft, self.draftKey == key, !SpokenCommand.mayBeCoding(text) { return self.commitIfMeant(key, text) }
            self.sort(key, text, typed: false)
        }
    }

    /// A draft goes on when the AI agrees that the whole sentence was an instruction.
    private func commitIfMeant(_ key: String, _ text: String) { sort(key, text, typed: false) }

    /// Every piece of speech from the other transcription, for captions and early starts.
    func speech(_ kind: ChatMessage.Kind, key: String, text: String, ended: Bool) {
        caption(kind, text, ended: ended)
        if kind == .you { live.wake() }
        if kind == .you, !ended, live.state != .on { hearing(text, key: key) }
    }

    // MARK: Approvals

    /// Puts a yes/no question in the panel. Only a click or the shortcut answers it, never the voice.
    @MainActor
    func ask(_ title: String, detail: String) async -> Bool {
        guard isRunning else { return false }
        return await withCheckedContinuation { continuation in
            show(approval: UUID().uuidString, title: title, detail: detail) { continuation.resume(returning: $0) }
        }
    }

    private func show(approval id: String, title: String, detail: String, answer: @escaping (Bool) -> Void) {
        approvals[id] = answer
        items.append(AgentItem(id: id, content: .approval(.init(title: title, detail: detail))))
        needsAnswer = false
        status = "Waiting for your OK"
        owner?.showPanel()
        NSSound(named: "Tink")?.play()
    }

    func answer(_ id: String, _ yes: Bool) {
        guard let reply = approvals.removeValue(forKey: id) else { return }
        change(id) { if case .approval(var approval) = $0 { approval.answer = yes; $0 = .approval(approval) } }
        reply(yes)
    }

    /// The newest open question, for the keyboard shortcuts.
    func answerLatest(_ yes: Bool) {
        if let id = items.last(where: { approvals[$0.id] != nil })?.id { answer(id, yes) }
    }

    var isWaitingForApproval: Bool { !approvals.isEmpty }

    private func cancelQuestions() {
        for id in Array(approvals.keys) { answer(id, false) }
        actions.values.forEach { $0.cancel() }
        actions = [:]
        needsAnswer = false
    }

    // MARK: Connection

    func connect() {
        wanted = true
        guard socket == nil, let url = URL(string: "ws://127.0.0.1:\(BackendProcess.port)/api/agent/ws") else { return }
        var request = URLRequest(url: url)
        request.setValue(BackendProcess.token, forHTTPHeaderField: "X-Autobots-Token")
        let task = URLSession.shared.webSocketTask(with: request)
        task.maximumMessageSize = 16_000_000
        socket = task
        task.resume()
        task.sendPing { [weak self] error in
            DispatchQueue.main.async { if let self, self.socket === task, error == nil { self.isConnected = true; self.live.connectionChanged(true) } }
        }
        receive(task)
    }

    private func receive(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.socket === task else { return }
                switch result {
                case .success(let message):
                    if case .data(let data) = message, data.first == 1 { self.live.play(data.dropFirst()) }
                    if case .string(let text) = message,
                       let event = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] { self.handle(event) }
                    self.receive(task)
                case .failure:
                    self.socket = nil
                    self.isConnected = false
                    self.sorting = [:]
                    self.isSorting = false
                    self.live.connectionChanged(false)
                    self.reviews.values.forEach { $0.resume(returning: false) }
                    self.reviews = [:]
                    if self.isRunning {
                        self.add(.problem("The connection to the agent was lost, so the task ended. Changed files are still there."))
                        self.ended()
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if self.wanted { self.connect() } }
                }
            }
        }
    }

    func send(raw data: Data) { socket?.send(.data(data)) { _ in } }

    func send(_ message: [String: Any]) {
        guard let socket, let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        socket.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
    }

    private func ended() {
        cancelQuestions()
        for i in items.indices {
            if case .tool(var tool) = items[i].content, tool.ok == nil { tool.ok = false; items[i].content = .tool(tool) }
        }
        computer.taskEnded()
        isRunning = false
        isDraft = false
        taskID = nil
        if let next = waitingForDraft {
            waitingForDraft = nil
            DispatchQueue.main.async { [weak self] in self?.submit(next) }
        }
        status = ""
        isPaused = false
        endWorkflowTask(outcome?.ok ?? false, outcome?.note ?? "It ended before it was finished.")
        outcome = nil
    }

    // MARK: Events

    private func add(_ content: AgentItem.Content, id: String = UUID().uuidString) {
        items.append(AgentItem(id: id, content: content))
        if items.count > 600 { items.removeFirst(100) }
    }

    private func change(_ id: String, _ edit: (inout AgentItem.Content) -> Void) {
        if let i = items.lastIndex(where: { $0.id == id }) { edit(&items[i].content) }
    }

    /// One event from the backend. What each holds is set in services/agent/loop.py.
    func handle(_ event: [String: Any]) {
        func text(_ key: String) -> String { event[key] as? String ?? "" }
        let id = text("id"), task = text("task")
        switch text("type") {
        case "task": taskID = task
        case "status": if approvals.isEmpty { status = text("text") }
        case "plan":
            let steps = (event["steps"] as? [[String: Any]] ?? []).enumerated().map {
                AgentItem.Step(id: $0.offset + 1, what: $0.element["what"] as? String ?? "", place: $0.element["where"] as? String ?? "code")
            }
            add(.plan(title: text("title"), steps: steps, checks: event["checks"] as? [String] ?? []), id: "plan-" + task)
        case "step":
            let number = event["number"] as? Int ?? 0
            change("plan-" + task) {
                guard case .plan(let title, var steps, let checks) = $0, let i = steps.firstIndex(where: { $0.id == number }) else { return }
                steps[i].state = text("state")
                steps[i].note = text("note")
                $0 = .plan(title: title, steps: steps, checks: checks)
            }
        case "say": add(.say(text("text")))
        case "tool":
            add(.tool(.init(name: text("name"), title: text("title"), command: text("detail"))), id: id)
            status = text("title")
        case "tool_end":
            change(id) {
                guard case .tool(var tool) = $0 else { return }
                tool.ok = event["ok"] as? Bool ?? false
                tool.output = text("output")
                tool.diff = text("diff")
                tool.seconds = event["seconds"] as? Double
                $0 = .tool(tool)
            }
        case "approval":
            show(approval: id, title: text("title"), detail: text("detail")) { [weak self] in self?.send(["type": "answer", "id": id, "ok": $0]) }
        case "question":
            add(.question(text("text")))
            needsAnswer = true
            status = "Waiting for your answer"
            owner?.showPanel()
        case "act":
            let name = text("name"), args = event["args"] as? [String: Any] ?? [:]
            actions[id] = Task { @MainActor [weak self] in
                guard let self else { return }
                let done = await self.computer.perform(name, args)
                guard self.actions.removeValue(forKey: id) != nil else { return } // stopped meanwhile
                var reply: [String: Any] = ["type": "answer", "id": id, "ok": done.ok, "text": done.text]
                if let image = done.image { reply["image"] = image.base64EncodedString() }
                self.send(reply)
            }
        case "check": add(.check(ok: event["ok"] as? Bool ?? false, missing: event["missing"] as? [String] ?? []))
        case "done":
            // A draft you never finished leaves nothing behind.
            if isDraft || event["quiet"] as? Bool == true { return ended() }
            outcome = (event["ok"] as? Bool ?? false, event["stopped"] as? Bool == true ? "You stopped it." : text("summary"))
            add(.result(.init(
                task: task, ok: event["ok"] as? Bool ?? false, stopped: event["stopped"] as? Bool ?? false,
                isAnswer: event["answer"] as? Bool ?? false, summary: text("summary"), how: text("how"),
                missing: event["missing"] as? [String] ?? [], files: event["files"] as? [String] ?? [],
                tokens: event["tokens"] as? Int ?? 0, seconds: event["seconds"] as? Int ?? 0)), id: "done-" + task)
            ended()
        case "refused":
            outcome = (false, text("text"))
            add(.problem(text("text")))
            ended()
        case "steps":
            stepWriters.removeValue(forKey: id)?(event["steps"] as? [String] ?? [], text("done_when"), text("error"))
        case "undone":
            let files = event["files"] as? [String] ?? [], left = event["left"] as? [String] ?? []
            var note = text("error")
            if note.isEmpty {
                note = "Put back \(files.count) file\(files.count == 1 ? "" : "s")."
                if !left.isEmpty { note += " Left alone because they changed since: " + left.joined(separator: ", ") }
            }
            change("done-" + task) { if case .result(var result) = $0 { result.undone = note; $0 = .result(result) } }
        case "live": live.handle(state: text("state"), text: text("text"))
        case "live_words": liveWords(text("text"))
        case "live_says": saying = String((saying + text("text")).suffix(300))
        case "live_delegate": liveDelegate()
        case "reviewed": reviews.removeValue(forKey: id)?.resume(returning: event["ok"] as? Bool ?? false)
        case "translated":
            // Late ones would jump back in time.
            if captionsTo != nil, Int(id) == captionNumber { Task { @MainActor in overlay.caption(text("text")) } }
        case "heard":
            guard sorting.removeValue(forKey: id) != nil else { return }
            isSorting = false
            let instruction = text("task"), onScreen = text("lane") == "screen"
            if id == workflowTask?.key { return text("kind") == "error" ? endWorkflowTask(false, instruction) : startWorkflowTask(onScreen: onScreen) }
            switch text("kind") {
            case "task" where isDraft, "change" where isDraft: onScreen ? commit(instruction) : { waitingForDraft = instruction; dropDraft() }()
            case "talk" where isDraft: dropDraft()
            case "task", "change": isRunning ? submit(instruction) : start(instruction, onScreen: onScreen)
            case "error": owner?.show(notice: instruction)
            default: break
            }
        default: break
        }
        if event["type"] as? String != "question", ["say", "tool", "done"].contains(text("type")) { needsAnswer = false }
    }

    // MARK: Esc

    /// While the panel is open, Esc twice within a second stops everything and closes it, in
    /// whatever app it is pressed. macOS only shows other apps' keys with Accessibility
    /// permission; ⌃⌥Space and ⌃⌥X work without.
    func watchEsc(_ on: Bool) {
        escMonitors.forEach(NSEvent.removeMonitor)
        escMonitors = []
        guard on else { return }
        var last = -10.0
        let pressed: (NSEvent) -> Void = { [weak self] event in
            guard let self, self.escStops, !event.isARepeat, !ComputerControl.isOurs(event) else { return }
            guard event.keyCode == 53 else { return last = -10 }
            if event.timestamp - last < 1 { self.owner?.closePanel() }
            last = event.timestamp
        }
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: pressed) { escMonitors.append(monitor) }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { pressed($0); return $0 }) { escMonitors.append(monitor) }
    }
}

/// Spoken words that act at once, without asking the AI.
enum SpokenCommand {
    private static let filler: Set<String> = ["please", "now", "it", "that", "this", "ok", "okay", "hey", "autobots", "autobot", "just", "the", "task", "right"]
    /// The first words of something to do on the screen: a verb and what it is about.
    static func isBeginning(_ text: String) -> Bool {
        text.range(of: #"^\W*((hey|hi|okay|ok|so|now|please|and|autobots?|can you|could you|would you|will you|i want you to|let's|go ahead and)\W+)*(open|launch|start|switch to|go to|bring up|pull up|search|google|look up|find|show me|play|write|type|create|make|click|scroll|draw|circle|point)\s+\w+(\W+\w+)*"#,
                   options: [.regularExpression, .caseInsensitive]) != nil && text.split(separator: " ").count >= 3
    }

    /// Words that could mean work on code or files in a project; the AI then decides.
    static func mayBeCoding(_ text: String) -> Bool {
        text.range(of: #"\b(code|coding|script|bugs?|debug|tests?|function|class|refactor|compile|repo|repository|git|commit|project|program|build (me )?an?|python|javascript|typescript|swift|html|css|react|web ?page|web ?site|web ?app|api|backend|frontend|npm|pip|\w+\.(py|js|ts|swift|html|css|json|md))\b"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let stops: Set<String> = ["stop", "cancel", "abort", "halt"]

    /// True for "close Autobots" or "okay, quit this Autobot now", not for "close the Autobots tab".
    static func isQuit(_ text: String) -> Bool {
        text.range(of: #"^(\W*(hey|hi|okay|ok|so|now|please|and|just|can you|could you))*\W*(close|quit|exit|turn off|shut down)\W+((this|the|my) (app|application)\W+)?((close|quit|exit)\W+)?((this|the|my)\W+)?auto ?bots?(\W+(app|application|now|please))*\W*$"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// True for "stop", "okay stop it now" and the like, not for "stop the server when it's done".
    static func isStop(_ text: String) -> Bool {
        let words = text.lowercased().components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty && !filler.contains($0) }
        return !words.isEmpty && words.allSatisfy(stops.contains)
    }
}
