import AppKit
import Combine

/// One box of a workflow: Start, a task or End.
struct WorkflowBlock: Codable, Identifiable, Equatable {
    enum State: String, Codable { case idle, waiting, running, done, failed, skipped }

    var id = UUID()
    /// What to do, in your own words. Optional in Start and End.
    var text = ""
    /// The same, written as steps.
    var steps: [String] = []
    /// How the last run went.
    var state = State.idle
    var note = ""

    var isEmpty: Bool { text.trimmed.isEmpty && steps.allSatisfy(\.trimmed.isEmpty) }
}

struct WorkflowSchedule: Codable, Equatable {
    enum Kind: String, Codable, CaseIterable { case manual, once, daily, weekdays, days, hours }

    var kind = Kind.manual
    /// Minutes after midnight.
    var minute = 9 * 60
    /// For "once".
    var date = Date()
    /// For "days": 1 is Sunday, as in Calendar.
    var days: Set<Int> = [2]
    /// For "hours": a part of 24, so that the times are the same every day.
    var hours = 4

    /// The first start after a moment, or nil if there is none.
    func next(after now: Date, calendar: Calendar = .current) -> Date? {
        let today = calendar.startOfDay(for: now)
        func start(_ day: Date, _ minute: Int) -> Date? { calendar.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: day) }
        switch kind {
        case .manual: return nil
        case .once: return start(calendar.startOfDay(for: date), minute).flatMap { $0 > now ? $0 : nil }
        case .daily, .weekdays, .days:
            for ahead in 0...7 {
                guard let day = calendar.date(byAdding: .day, value: ahead, to: today), let at = start(day, minute), at > now else { continue }
                let weekday = calendar.component(.weekday, from: day)
                if kind == .daily || (kind == .weekdays ? (2...6).contains(weekday) : days.contains(weekday)) { return at }
            }
            return nil
        case .hours:
            let every = max(hours, 1) * 60, first = minute % every
            for ahead in 0...1 {
                guard let day = calendar.date(byAdding: .day, value: ahead, to: today) else { continue }
                for at in stride(from: first, to: 24 * 60, by: every).compactMap({ start(day, $0) }) where at > now { return at }
            }
            return nil
        }
    }

    var summary: String {
        let time = Self.clock(minute)
        switch kind {
        case .manual: return "When you press Run"
        case .once: return "Once, \(date.formatted(.dateTime.day().month())) at \(time)"
        case .daily: return "Every day at \(time)"
        case .weekdays: return "Monday to Friday at \(time)"
        case .days:
            let names = Calendar.current.shortWeekdaySymbols
            return days.isEmpty ? "No days chosen" : days.sorted().map { names[$0 - 1] }.joined(separator: ", ") + " at \(time)"
        case .hours: return "Every \(hours == 1 ? "hour" : "\(hours) hours"), counted from \(time)"
        }
    }

    static func clock(_ minute: Int) -> String {
        (Calendar.current.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: Date()) ?? Date()).formatted(date: .omitted, time: .shortened)
    }
}

struct Workflow: Codable, Identifiable, Equatable {
    var id = UUID()
    var title = "New workflow"
    /// Nil until you drag them in.
    var start: WorkflowBlock?
    var tasks: [WorkflowBlock] = []
    var end: WorkflowBlock?
    var schedule = WorkflowSchedule()
    /// Starts by itself at its times.
    var isOn = false
    var doneWhen = ""
    var showsResult = true
    var lastRun: Date?
    var lastResult = ""
    var lastFailed = false

    /// What is missing before it can run, or nil.
    var missing: String? {
        if start == nil { return "Drag in Start" }
        if tasks.isEmpty { return "Drag in a task" }
        if let i = tasks.firstIndex(where: \.isEmpty) { return "Write what task \(i + 1) should do" }
        return end == nil ? "Drag in End" : nil
    }

    var blocks: [WorkflowBlock] { [start].compactMap { $0 } + tasks + [end].compactMap { $0 } }

    func name(of id: UUID) -> String {
        if id == start?.id { return "Start" }
        if id == end?.id { return "End" }
        return "Task \((tasks.firstIndex { $0.id == id } ?? 0) + 1)"
    }

    /// Changes one box, wherever it is.
    mutating func edit(_ id: UUID, _ change: (inout WorkflowBlock) -> Void) {
        if start?.id == id { change(&start!) } else if end?.id == id { change(&end!) }
        else if let i = tasks.firstIndex(where: { $0.id == id }) { change(&tasks[i]) }
    }

    /// Puts a new task, or one that is already here, at a place between Start and End.
    mutating func place(task id: UUID?, at index: Int) {
        var index = min(max(index, 0), tasks.count), block = WorkflowBlock()
        if let id {
            guard let old = tasks.firstIndex(where: { $0.id == id }) else { return }
            block = tasks.remove(at: old)
            if old < index { index -= 1 }
        }
        tasks.insert(block, at: index)
    }

    /// What the agent is told for one box, or nil when there is nothing to do in it.
    func instruction(for id: UUID) -> String? {
        guard let block = blocks.first(where: { $0.id == id }) else { return nil }
        let checks = id == end?.id && !doneWhen.trimmed.isEmpty
        guard !block.isEmpty || checks else { return nil }
        var lines = ["\(name(of: id)) of the workflow “\(title)”, which has \(tasks.count) task\(tasks.count == 1 ? "" : "s"). Do only this:"]
        if !block.text.trimmed.isEmpty { lines.append(block.text.trimmed) }
        let steps = block.steps.map(\.trimmed).filter { !$0.isEmpty }
        if !steps.isEmpty { lines.append("Steps:\n" + steps.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")) }
        if checks { lines.append("\(block.isEmpty ? "Look" : "Then look") and check that this is true: \(doneWhen.trimmed)\nIf it isn't, the workflow didn't work.") }
        return lines.joined(separator: "\n\n")
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Keeps your workflows, starts them on time and runs their boxes one after the other. Main thread only.
final class WorkflowStore: ObservableObject {
    /// The small card at the top of the screen.
    enum Card: Equatable {
        case starting(String, seconds: Int)
        case finished(String, detail: String, ok: Bool)
    }

    weak var owner: AppModel?
    @Published private(set) var items: [Workflow] = []
    /// The one open on the page.
    @Published var openID: UUID?
    @Published private(set) var runningID: UUID?
    @Published private(set) var card: Card?
    /// When each one starts by itself. Only kept in memory: a start missed while Autobots was closed is gone.
    @Published private(set) var next: [UUID: Date] = [:]
    @Published private(set) var writing: UUID?
    @Published private(set) var problem = ""

    static let countdown = 10
    /// A start this late means that the Mac was asleep.
    static let grace: TimeInterval = 25
    private let key = "Workflows.v1"
    private var queue: [UUID] = []
    private var waiting: [UUID] = []
    private var startsIn: Timer?
    private var clock: Timer?
    private var hidesAfter = false
    /// Stop was pressed, maybe between two tasks.
    private var isStopping = false
    private var watchers: [NSObjectProtocol] = []
    /// Tests put a pretend agent here.
    var runner: ((String, String, @escaping (Bool, String) -> Void) -> Void)?

    init() {
        if !isSelfTest { load() }
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
        // Nothing that was about to start may start after the Mac wakes up.
        watchers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.dropWaiting("Skipped: the Mac went to sleep")
        })
    }

    // MARK: Keeping

    private func load() {
        let saved = UserDefaults.standard
        if let data = saved.data(forKey: key) {
            items = (try? JSONDecoder().decode([Workflow].self, from: data)) ?? []
            // Kept aside instead of being overwritten by the next change.
            if items.isEmpty, data.count > 2 { saved.set(data, forKey: key + ".unreadable") }
        } else {
            struct Old: Decodable { var title: String; var text: String }
            let old = saved.data(forKey: "SavedTasks.v1").flatMap { try? JSONDecoder().decode([Old].self, from: $0) } ?? []
            items = old.filter { !$0.text.trimmed.isEmpty }.map {
                Workflow(title: $0.title, start: WorkflowBlock(), tasks: [WorkflowBlock(text: $0.text)], end: WorkflowBlock())
            }
        }
        // A run that was cut off by quitting.
        for i in items.indices {
            for block in items[i].blocks where [.running, .waiting].contains(block.state) { items[i].edit(block.id) { $0.state = .idle } }
        }
        for item in items { plan(item) }
    }

    private func save() {
        guard !isSelfTest, let data = try? JSONEncoder().encode(items) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    func item(_ id: UUID?) -> Workflow? { items.first { $0.id == id } }

    @discardableResult func add() -> UUID {
        let item = Workflow(title: "Workflow \(items.count + 1)")
        items.append(item)
        openID = item.id
        save()
        return item.id
    }

    func delete(_ id: UUID) {
        if runningID == id { owner?.stopEverything() }
        waiting.removeAll { $0 == id }
        items.removeAll { $0.id == id }
        next[id] = nil
        if openID == id { openID = nil }
        save()
    }

    func update(_ id: UUID, _ change: (inout Workflow) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        let before = items[i]
        var item = before
        change(&item)
        guard item != before else { return }
        items[i] = item
        if item.schedule != before.schedule || item.isOn != before.isOn { plan(item) }
        save()
    }

    // MARK: Starting on time

    private func plan(_ item: Workflow, after now: Date = Date()) { next[item.id] = item.isOn ? item.schedule.next(after: now) : nil }

    /// Starts what is due. A start that was missed is skipped, never made up for.
    func tick(now: Date = Date(), isLocked: Bool = WorkflowStore.screenIsLocked) {
        for item in items {
            guard let due = next[item.id], due <= now else { continue }
            plan(item, after: now)
            if item.schedule.kind == .once { update(item.id) { $0.isOn = false } }
            let time = due.formatted(date: .omitted, time: .shortened)
            if now.timeIntervalSince(due) > Self.grace { skip(item.id, "Skipped at \(time): the Mac was asleep") }
            else if isLocked { skip(item.id, "Skipped at \(time): the screen was locked") }
            else if let missing = item.missing { skip(item.id, "Skipped at \(time): \(missing.lowercased()) first") }
            else if item.id != runningID, !waiting.contains(item.id) { waiting.append(item.id) }
        }
        startWaiting()
    }

    private func skip(_ id: UUID, _ why: String) { update(id) { $0.lastResult = why; $0.lastFailed = true } }

    private func dropWaiting(_ why: String) {
        startsIn?.invalidate()
        startsIn = nil
        if case .starting = card { card = nil }
        waiting.forEach { skip($0, why) }
        waiting = []
    }

    static var screenIsLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// Counts down before a start you didn't press, so you can say no.
    private func startWaiting() {
        guard let id = waiting.first, startsIn == nil, runningID == nil, let owner, !owner.agent.isRunning, let item = item(id) else { return }
        var left = Self.countdown
        showCard(.starting(item.title, seconds: left))
        NSSound(named: "Tink")?.play()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            left -= 1
            if left > 0 { return self.card = .starting(item.title, seconds: left) }
            self.startsIn?.invalidate()
            self.startsIn = nil
            self.card = nil
            self.waiting.removeAll { $0 == id }
            // You gave it something else to do in the meantime.
            if owner.agent.isRunning { self.waiting.insert(id, at: 0) } else { self.run(id) }
        }
        RunLoop.main.add(timer, forMode: .common)
        startsIn = timer
    }

    func cancelStart() {
        guard startsIn != nil, let id = waiting.first else { return }
        startsIn?.invalidate()
        startsIn = nil
        waiting.removeFirst()
        skip(id, "You cancelled the last start")
        closeCard()
    }

    // MARK: Running

    /// Runs all boxes, or just one of them.
    func run(_ id: UUID, only block: UUID? = nil) {
        guard let owner, runningID == nil, let item = item(id), block != nil || item.missing == nil else { return }
        guard !owner.agent.isRunning else { return owner.show(notice: "Stop the running task first") }
        queue = item.blocks.map(\.id).filter { block == nil || $0 == block }
        update(id) { item in
            for id in queue { item.edit(id) { $0.state = .waiting; $0.note = "" } }
            item.lastRun = Date()
        }
        runningID = id
        isStopping = false
        card = nil
        prepare()
        owner.agent.inWorkflow = true
        step()
    }

    /// The next box. Start and End without words of their own are done at once.
    private func step() {
        guard let id = runningID, let item = item(id) else { return finish("It was deleted", ok: false) }
        guard let block = queue.first else {
            let answer = item.tasks.last?.note ?? ""
            return finish(answer.isEmpty ? "All tasks are done." : answer, ok: true)
        }
        queue.removeFirst()
        guard let words = item.instruction(for: block) else {
            update(id) { $0.edit(block) { $0.state = .done } }
            return step()
        }
        update(id) { $0.edit(block) { $0.state = .running } }
        // Only your own words count as your OK for sending, paying or deleting; steps may be written by the AI.
        let yours = item.blocks.first { $0.id == block }?.text ?? ""
        let work = runner ?? { [weak self] in self?.owner?.agent.runTask($0, yours: $1, done: $2) }
        work(words, yours) { [weak self] ok, note in
            guard let self, self.runningID == id else { return }
            self.update(id) { $0.edit(block) { $0.state = ok ? .done : .failed; $0.note = note } }
            if ok, !self.isStopping { return self.step() }
            self.finish("\(item.name(of: block)): \(ok ? "You stopped it." : note)", ok: false)
        }
    }

    private func finish(_ detail: String, ok: Bool) {
        guard let id = runningID else { return }
        let title = item(id)?.title ?? "Workflow", shows = item(id)?.showsResult ?? true
        update(id) { item in
            for block in queue { item.edit(block) { $0.state = .skipped } }
            item.lastResult = ok ? "Done" : "Stopped at \(detail)"
            item.lastFailed = !ok
        }
        queue = []
        runningID = nil
        owner?.agent.inWorkflow = false
        guard item(id) != nil, !isStopping, !ok || shows else { return closeCard() }
        showCard(.finished(title, detail: detail, ok: ok))
        NSSound(named: ok ? "Glass" : "Basso")?.play()
        guard ok else { return }
        let shown = card
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in if self?.card == shown { self?.closeCard() } }
    }

    /// Makes room for the agent, and remembers to put the panel away again.
    private func prepare() {
        guard let owner else { return }
        if owner.settingsOpen || !owner.isPanelVisible { hidesAfter = !owner.isPlaying }
        owner.showPanel()
    }

    /// Settings shows the card itself, so it stays open.
    private func showCard(_ new: Card) {
        if owner?.settingsOpen != true { prepare() }
        card = new
    }

    func closeCard() {
        card = nil
        guard hidesAfter, runningID == nil, let owner, !owner.settingsOpen, !owner.isPlaying, !owner.showsBar, !owner.agent.isRunning else { return }
        hidesAfter = false
        owner.closePanel()
    }

    /// Everything is being stopped: also what was about to start.
    func stopAll() {
        isStopping = runningID != nil
        if startsIn != nil { cancelStart() }
        if case .finished = card { card = nil }
    }

    // MARK: Steps

    /// Turns a task's words into steps you can edit, and fills in when the workflow is done if that is empty.
    func writeSteps(_ id: UUID, block: UUID) {
        guard writing == nil, let agent = owner?.agent, let text = item(id)?.blocks.first(where: { $0.id == block })?.text.trimmed, !text.isEmpty else { return }
        writing = block
        problem = ""
        agent.writeSteps(text) { [weak self] steps, doneWhen, error in
            guard let self else { return }
            self.writing = nil
            guard error.isEmpty else { return self.problem = error }
            self.update(id) { item in
                item.edit(block) { $0.steps = steps }
                if item.doneWhen.trimmed.isEmpty, item.tasks.last?.id == block { item.doneWhen = doneWhen }
            }
        }
    }
}
