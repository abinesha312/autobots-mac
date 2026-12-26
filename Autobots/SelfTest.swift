#if DEBUG
import AppKit
import AVFoundation

/// `Autobots --self-test <folder>` drives the real app and writes results and pictures there.
/// `--live <project> <sound file>` speaks to the live voice.
/// `--task <project> <words>` runs a real task, `--say <project> <sound file>` a spoken one, and
/// `--apps <project> <words>` one that uses other apps. In tests only, questions are answered by themselves.
@MainActor enum SelfTest {
    private static var log = ""
    private static var folder = URL(fileURLWithPath: "/")

    static func runIfRequested(viewModel vm: AppModel, showSettings: @escaping () -> Void) {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--self-test"), args.count > i + 1 else { return }
        folder = URL(fileURLWithPath: args[i + 1])
        Task { @MainActor in
            await wait(1.5)
            if args.contains("--drag") { await dragging(vm, showSettings) }
            else if let k = args.firstIndex(where: { ["--task", "--say", "--apps", "--live", "--workflow"].contains($0) }), args.count > k + 2 {
                if args[k] == "--workflow" { await realWorkflow(vm, Array(args[(k + 1)...])) } else { await work(vm, project: args[k + 1], input: args[k + 2], mode: args[k]) }
            } else {
                await panel(vm, showSettings)
            }
            note(nil, "done")
        }
    }

    private static func note(_ ok: Bool?, _ name: String, _ detail: String = "") {
        log += (ok == nil ? "INFO" : ok! ? "PASS" : "FAIL") + " \(name) \(detail)\n"
        try? log.write(to: folder.appendingPathComponent("results.txt"), atomically: true, encoding: .utf8)
    }

    private static func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    private static func until(_ limit: Double, _ done: () -> Bool) async -> Bool {
        let end = Date() + limit
        while Date() < end { if done() { return true }; await wait(0.1) }
        return done()
    }

    private static func snap(_ window: NSWindow?, _ name: String) {
        guard let view = window?.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent(name + ".png"))
    }

    private static var side: NSWindow? { NSApp.windows.first { $0 is SidePanel } }
    private static var settings: NSWindow? { NSApp.windows.first { $0.title == "Autobots" } }

    // MARK: Panel and Settings

    private static func panel(_ vm: AppModel, _ showSettings: () -> Void) async {
        vm.audioMonitor.injecting = true
        showSettings(); await wait(0.6)
        note(settings?.isVisible == true && side?.isVisible != true, "opens on Settings, without the panel")
        note(!vm.isPlaying, "not listening before Start")
        if let data = Bolt.menuImage.tiffRepresentation { try? NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("menu-icon.png")) }
        if let window = settings {
            note(window.level == .normal, "Settings can go behind other apps")
            let first = window.frame
            window.setFrame(NSRect(x: first.minX, y: first.minY, width: 700, height: 480), display: true); await wait(0.3); snap(window, "size-small")
            window.performZoom(nil); await wait(0.8); snap(window, "size-large")
            note(window.frame.width > (window.screen?.visibleFrame.width ?? 0) * 0.95, "the green button fills the screen", "\(window.frame)")
            window.setFrame(first, display: true)
            window.performMiniaturize(nil); await wait(1.2)
            note(window.isMiniaturized, "the yellow button minimizes")
            showSettings(); await wait(1)
            note(!window.isMiniaturized && window.isVisible, "Settings comes back from the Dock")
        }
        for tab in SettingsTab.allCases { vm.settingsTab = tab; await wait(0.35); snap(settings, "settings-\(tab)") }

        vm.startApplication(); await wait(1)
        guard let side, let area = side.screen?.visibleFrame else { return note(false, "panel on screen") }
        note(!side.isVisible && settings?.isVisible != true, "Start closes Settings and shows no bar")
        note(vm.agent.speaksReplies == false, "silent")
        vm.showsBar = true; await wait(1)
        note(side.isVisible, "typing brings the bar")
        vm.showsBar = true
        note(vm.isPlaying && !vm.micMuted, "Start turns on listening")
        note(side.frame.height <= 60 && side.frame.width <= 360, "small", "\(side.frame)")
        note(abs(side.frame.midX - area.midX) < 1 && side.frame.maxY > area.maxY - 12, "top centre")
        snap(side, "1-bar")
        vm.place = ScreenSide.left.place; await wait(0.3)
        note(side.frame.minX - area.minX < 12, "moves left")
        vm.place = CGPoint(x: 0.5, y: 0.95); vm.showsDetails = true; await wait(0.5)
        note(area.contains(side.frame), "opens upwards near the bottom", "\(side.frame)"); snap(side, "2-details-up")
        vm.showsDetails = false; vm.showsBar = true; vm.place = ScreenSide.center.place; await wait(0.5)
        note(side.frame.height <= 60, "small again")
        vm.showsBar = false; await wait(0.8)
        note(!side.isVisible, "the bar goes away")
        note(!side.canBecomeKey, "never takes focus")
        vm.hidesFromSharing = true; await wait(0.2)
        note(side.sharingType == .none, "hidden from screen sharing")
        vm.hidesFromSharing = false

        let agent = vm.agent
        let overlay = ScreenOverlay()
        overlay.draw([ScreenMark(shape: .circle, frame: CGRect(x: 300, y: 300, width: 90, height: 30), text: "Click here first"),
                      ScreenMark(shape: .arrow, frame: CGRect(x: 600, y: 420, width: 36, height: 36), text: "")])
        let mouse = NSEvent.mouseLocation
        await overlay.move(to: CGPoint(x: 900, y: 600), seconds: 0)
        let trip = Task { await overlay.move(to: CGPoint(x: 480, y: 380), seconds: 0.6) }
        var stops: [CGFloat] = []
        for _ in 0..<5 { await wait(0.08); stops.append(overlay.cursor?.x ?? 0) }
        await trip.value
        note(zip(stops, stops.dropFirst()).allSatisfy { $0 > $1 } && overlay.cursor == CGPoint(x: 480, y: 380), "the cursor travels to its target", "\(stops.map(Int.init))")
        overlay.ring(at: CGPoint(x: 480, y: 380)); await wait(0.15)
        note(NSEvent.mouseLocation == mouse, "your pointer stays where it is")
        note(overlay.pictureWindow?.ignoresMouseEvents == true, "clicks go through the drawings"); snap(overlay.pictureWindow, "0-drawing")
        overlay.caption("Good morning, everyone. Let us begin.") {}
        await wait(0.3); snap(overlay.captionWindow, "0-caption")
        overlay.caption(nil)
        note(overlay.captionWindow?.isVisible != true, "captions go away")
        overlay.draw([]); overlay.hideCursor(); await wait(0.1)
        note(overlay.pictureWindow?.isVisible != true, "drawings go away")
        agent.sorting["sorted"] = "build a page"
        agent.handle(["type": "heard", "id": "sorted", "kind": "task", "task": "build a page", "lane": "project"])
        note(agent.waitingTask == "build a page", "a request sorted by the AI goes on")
        agent.forgetWaitingTask()
        agent.handle(["type": "plan", "task": "t", "title": "Currency page", "checks": ["The tests pass"], "steps": [
            ["what": "Write the page", "where": "code"], ["what": "Try it in the browser", "where": "browser"]]])
        agent.handle(["type": "step", "task": "t", "number": 1, "state": "done", "note": ""])
        agent.handle(["type": "tool", "id": "a", "name": "edit_file", "title": "Edit page.js", "detail": ""])
        agent.handle(["type": "tool_end", "id": "a", "ok": true, "output": "", "diff": "--- page.js\n+++ page.js\n@@ -1 +1 @@\n-let rate = 0\n+let rate = 1.1"])
        agent.handle(["type": "tool", "id": "b", "name": "run", "title": "Run the tests", "detail": "npm test"])
        agent.handle(["type": "tool_end", "id": "b", "ok": false, "output": "1 failed: rounding", "seconds": 2.0])
        agent.handle(["type": "approval", "id": "c", "title": "Install packages", "detail": "npm install vite"])
        await wait(0.6); snap(side, "3-question"); vm.showsDetails = true; await wait(0.5); snap(side, "3-steps"); vm.showsDetails = false
        note(agent.isWaitingForApproval, "a risky step waits for you")
        agent.answerLatest(false)
        note(!agent.isWaitingForApproval, "answering closes the question")
        agent.handle(["type": "done", "task": "t", "ok": true, "summary": "The page works and its 4 tests pass.", "files": ["page.js"], "tokens": 12_000, "seconds": 65])
        await wait(0.6); snap(side, "4-done")
        agent.dismiss(); await wait(0.8)
        note(!side.isVisible, "nothing left on the screen")

        agent.dismiss()
        vm.conversation.heard(.them, key: "x", text: "How would you design a rate limiter for a public API?", ended: true, segmentFinal: true, turnOver: true)
        await wait(0.6)
        note(!vm.conversation.messages.contains { $0.kind == .answer }, "talk is never answered as a chat")
        note(vm.systemAudio.status == .off, "this Mac's sound isn't recorded")
        note(await until(30) { agent.isConnected }, "connected to the agent")
        vm.togglePanel(); await wait(0.8)
        note(!side.isVisible && !vm.isPlaying, "the shortcut closes it and stops listening")
        vm.talk(); await wait(0.6)
        note(vm.isPlaying && !vm.micMuted && settings?.isVisible != true, "Talk listens")
        vm.typeTask(); await wait(0.6)
        note(vm.micMuted && vm.showsBar, "typing mutes the mic")
        vm.pressMic(); await wait(0.6)
        note(vm.isPlaying && !vm.micMuted, "choosing voice after typing keeps listening")
        vm.typeTask(); await wait(0.2); vm.typingEnded()
        note(vm.isPlaying && !vm.micMuted, "the mic is back after typing")
        showSettings(); await wait(0.6); vm.pressMic(); await wait(0.8)
        note(vm.isPlaying && !vm.micMuted && settings?.isVisible != true, "choosing voice leaves Settings")
        vm.backToSettings(); await wait(0.8)
        note(settings?.isVisible == true && !vm.isPlaying && !side.isVisible, "⌥Space stops the agent and shows Settings")
        await workflows(vm, showSettings)
        await environment(vm, showSettings)
        rules()
    }

    // MARK: Environment

    /// The page and its file, with made-up values in a test file. The real .env is never touched.
    private static func environment(_ vm: AppModel, _ showSettings: () -> Void) async {
        for (line, value) in [("A=b c # note", "b c"), ("export A='x # y'", "x # y"), ("A=\"q\\\"r\"", "q\"r"), ("A=", ""), ("A=k#1", "k#1"), ("A= # note", "")] { note(EnvFile.parse(line)?.value == value, "reads \(line)") }
        note(EnvFile.parse("# A=b") == nil && EnvFile.parse("no line") == nil, "comments aren't values")
        var file = EnvFile("# mine\nOLD=1\n\nQUOTED='a b' # keep\n")
        file.set("OLD", "it's a \\ test"); file.set("NEW", "n\n1")
        note(file.text == "# mine\nOLD='it\\'s a \\\\ test'\n\nQUOTED='a b' # keep\nNEW=n1\n" && file.values.first?.value == "it's a \\ test", "changes only its own lines", file.text.debugDescription)

        let store = vm.environment
        guard let url = store.file, url.path.hasPrefix(FileManager.default.temporaryDirectory.path) else { return note(false, "tests use their own file") }
        note(!store.canWork && !store.canHear, "an empty copy says that it needs keys")
        showSettings(); vm.settingsTab = .environment; await wait(0.5); snap(settings, "env-empty")
        store.paste("ANTHROPIC_API_KEY=sk-ant-test\nOPENAI_API_KEY=sk-your-openai-api-key-here\nDEEPGRAM_API_KEY=\"dg test\"\nLOG_LEVEL=INFO\n")
        note(store.canWork && store.canHear && !store.has("OPENAI_API_KEY") && store.others == ["LOG_LEVEL"] && !FileManager.default.fileExists(atPath: url.path), "a pasted .env fills the fields, without examples, and isn't saved yet")
        store.save(restart: false)
        let mode = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? Int
        let written = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        note(Set(written.split(separator: "\n")) == ["ANTHROPIC_API_KEY=sk-ant-test", "DEEPGRAM_API_KEY='dg test'", "LOG_LEVEL=INFO"] && mode == 0o600 && store.changed.isEmpty, "saved, and only you can read it")
        store.set("LOG_LEVEL", "DEBUG"); store.undo(); note(store.values["LOG_LEVEL"] == "INFO", "Undo brings the saved values back")
        note(store.add("MY_VALUE") && !store.add("MY_VALUE") && !store.add("not a name"), "new names are checked")
        store.set("OPENAI_API_KEY", "sk-wrong")
        await withTaskGroup(of: Void.self) { group in for service in EnvironmentStore.services { group.addTask { await store.check(service) } } }
        note(EnvironmentStore.services.allSatisfy { store.checks[$0.id] == .refused }, "every service refuses a wrong key", "\(store.checks)")
        await wait(0.3); snap(settings, "env-filled")
        let restarted = await Task.detached { BackendProcess.restart() && BackendProcess.waitUntilReady(timeout: 30) }.value
        note(restarted, "the backend restarts with new values")
        note(await until(15) { vm.agent.isConnected }, "and the agent connects again")
        // The keys in use now, each sent only to its own service. Nothing about them is written down.
        let real = EnvironmentStore(file: BackendProcess.folder?.appendingPathComponent(".env"))
        await withTaskGroup(of: Void.self) { group in for service in EnvironmentStore.services { group.addTask { await real.check(service) } } }
        for service in EnvironmentStore.services { note(nil, "\(service.name) key in use", "\(real.checks[service.id].map { "\($0)" } ?? "none")") }
    }

    // MARK: Workflows

    /// Building, starting on time, stopping and deleting, with a pretend agent.
    private static func workflows(_ vm: AppModel, _ showSettings: () -> Void) async {
        let store = vm.workflows, calendar = Calendar.current
        func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date { calendar.date(from: DateComponents(year: 2027, month: 3, day: day, hour: hour, minute: minute))! }
        // 5 March 2027 is a Friday.
        for (name, plan, now, wanted) in [
            ("every day, later today", WorkflowSchedule(kind: .daily), at(5, 8), at(5, 9) as Date?), ("every day, tomorrow", .init(kind: .daily), at(5, 9), at(6, 9)),
            ("Monday to Friday", .init(kind: .weekdays), at(5, 10), at(8, 9)), ("the same weekday next week", .init(kind: .days, days: [6]), at(5, 10), at(12, 9)),
            ("no days", .init(kind: .days, days: []), at(5, 8), nil), ("every 4 hours", .init(kind: .hours, hours: 4), at(5, 9, 30), at(5, 13)),
            ("every 4 hours over midnight", .init(kind: .hours, hours: 4), at(5, 21, 30), at(6, 1)), ("once", .init(kind: .once, date: at(7, 0)), at(5, 8), at(7, 9)),
            ("once, already over", .init(kind: .once, date: at(4, 0)), at(5, 8), nil), ("only by hand", .init(), at(5, 8), nil)] {
            note(plan.next(after: now) == wanted, "next start: \(name)")
        }

        showSettings(); vm.settingsTab = .tasks; await wait(0.5)
        let id = store.add()
        store.runner = { _, _, done in done(true, "") }
        store.run(id); note(store.runningID == nil && store.item(id)?.missing != nil, "an unfinished workflow doesn't run")
        store.update(id) { $0.title = "Morning summary"; $0.start = .init(); $0.end = .init(); for i in 0..<4 { $0.place(task: nil, at: i) } }
        let made = store.item(id)!.tasks.map(\.id)
        for (i, words) in ["Open Mail and read the new messages", "Write a short summary in Notes", "Look up the weather for today", "Add the weather under the summary"].enumerated() { store.update(id) { $0.edit(made[i]) { $0.text = words } } }
        store.update(id) { $0.place(task: made[0], at: 2) }
        note(store.item(id)!.tasks.map(\.id) == [made[1], made[0], made[2], made[3]], "dragging down reorders")
        store.update(id) { $0.place(task: made[0], at: 0) }
        note(store.item(id)!.tasks.map(\.id) == made && store.item(id)!.missing == nil, "dragging up reorders")
        store.update(id) { $0.edit(made[0]) { $0.steps = ["Open Mail", "Open each unread message", "Remember who wrote and what they want"] }; $0.doneWhen = "Notes shows the summary"; $0.schedule.kind = .weekdays; $0.isOn = true }
        note(store.next[id] != nil, "switched on, it has a next start")
        store.openID = nil; await wait(0.4); snap(settings, "flow-list")
        store.openID = id; await wait(0.5); snap(settings, "flow-start")

        var given: [String] = []
        store.runner = { words, _, done in given.append(words); DispatchQueue.main.async { done(true, "ok") } }
        store.run(id); _ = await until(3) { store.runningID == nil }
        note(given.count == 5 && zip(given, ["Task 1", "Task 2", "Task 3", "Task 4", "End"]).allSatisfy { $0.hasPrefix($1) }, "all tasks run in order, then the check", "\(given.count)")
        note(given.first?.contains("2. Open each unread") == true && store.item(id)!.blocks.allSatisfy { $0.state == .done }, "steps are passed on, and every box is done")
        await wait(0.6); snap(side, "flow-card-done"); store.closeCard(); await wait(0.4)
        note(!vm.isPanelVisible, "the panel goes away after a run")

        given = []
        store.runner = { words, _, done in given.append(words); DispatchQueue.main.async { done(given.count < 2, given.count < 2 ? "ok" : "Notes didn't open.") } }
        store.run(id); _ = await until(3) { store.runningID == nil }
        note(given.count == 2 && store.item(id)!.blocks.map(\.state) == [.done, .done, .failed, .skipped, .skipped, .skipped], "a failed task stops the workflow")
        await wait(0.6); snap(side, "flow-card-failed"); store.closeCard()
        given = []; store.run(id, only: made[2]); _ = await until(3) { store.runningID == nil }
        note(given.count == 1 && given[0].hasPrefix("Task 3"), "one task can run alone"); store.closeCard()

        var hold: ((Bool, String) -> Void)?
        given = []; store.runner = { words, _, done in given.append(words); hold = done }
        store.run(id); vm.stopEverything(); hold?(true, "ok"); await wait(0.3)
        note(store.runningID == nil && given.count == 1, "Stop between two tasks ends the workflow"); store.closeCard()

        // On time
        store.runner = { words, _, done in given.append(words); done(true, "") }
        given = []
        let due = store.next[id]!
        store.tick(now: due + 3600, isLocked: false)
        note(given.isEmpty && store.card == nil && store.item(id)!.lastResult.contains("asleep") && store.next[id]! > due + 3600, "after sleep it is skipped, not made up for")
        store.tick(now: store.next[id]! + 1, isLocked: true)
        note(store.card == nil && store.item(id)!.lastResult.contains("locked"), "a locked screen skips it too")
        showSettings(); await wait(0.5)
        store.tick(now: store.next[id]! + 1, isLocked: false); await wait(0.4)
        if case .starting = store.card { note(settings?.isVisible == true, "it counts down first, and Settings stays") } else { note(false, "it counts down first") }
        snap(settings, "flow-countdown")
        store.cancelStart()
        note(store.card == nil && given.isEmpty && store.runningID == nil, "Cancel stops that start")
        store.tick(now: store.next[id]! + 1, isLocked: false)
        note(await until(Double(WorkflowStore.countdown) + 3) { given.count == 5 && store.runningID == nil }, "it starts by itself after the countdown"); store.closeCard()

        store.runner = nil
        showSettings(); await wait(0.4); store.delete(id)
        note(store.items.isEmpty && store.next.isEmpty && store.openID == nil, "deleting removes it and its times"); await wait(0.3); snap(settings, "flow-empty")
    }

    /// Builds a workflow with the real mouse, which it moves for a few seconds.
    private static func dragging(_ vm: AppModel, _ showSettings: () -> Void) async {
        let store = vm.workflows
        showSettings(); vm.settingsTab = .tasks
        let id = store.add(); await wait(1)
        guard let window = settings, let height = NSScreen.screens.first?.frame.height, let old = CGEvent(source: nil)?.location else { return note(false, "window") }
        func drag(_ from: CGPoint, _ to: CGPoint) async {
            func post(_ kind: CGEventType, _ at: CGPoint) {
                CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: CGPoint(x: window.frame.minX + at.x, y: height - window.frame.maxY + at.y), mouseButton: .left)?.post(tap: .cghidEventTap)
            }
            post(.mouseMoved, from); await wait(0.15); post(.leftMouseDown, from); await wait(0.25)
            for i in 1...20 { let t = CGFloat(i) / 20; post(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)); await wait(0.03) }
            await wait(0.3); post(.leftMouseUp, to); await wait(0.9)
        }
        let below = CGPoint(x: 314, y: 520)
        await drag(CGPoint(x: 241, y: 146), below); note(store.item(id)?.start != nil, "Start can be dragged in")
        await drag(CGPoint(x: 311, y: 146), below); note(store.item(id)?.tasks.count == 1, "a task can be dragged in")
        await drag(CGPoint(x: 311, y: 146), below); note(store.item(id)?.tasks.count == 2, "a second task goes after it")
        await drag(CGPoint(x: 388, y: 146), below); note(store.item(id)?.end != nil, "End can be dragged in")
        snap(window, "drag")
        let first = store.item(id)?.tasks.first?.id
        await drag(CGPoint(x: 330, y: 280), CGPoint(x: 330, y: 372)); note(first != nil && store.item(id)?.tasks.last?.id == first, "a task can be dragged to another place")
        snap(window, "drag-moved")
        CGWarpMouseCursorPosition(old)
    }

    /// Writes steps for real, and runs the given tasks as one workflow.
    private static func realWorkflow(_ vm: AppModel, _ words: [String]) async {
        let store = vm.workflows
        guard await until(40, { vm.agent.isConnected }) else { return note(false, "connected") }
        let id = store.add()
        store.update(id) { $0.title = "Test"; $0.start = .init(); $0.end = .init(); $0.tasks = words.map { WorkflowBlock(text: $0) } }
        store.writeSteps(id, block: store.item(id)!.tasks[0].id)
        _ = await until(50) { store.writing == nil }
        note(!store.item(id)!.tasks[0].steps.isEmpty, "steps written", "\(store.item(id)!.tasks[0].steps) | done when: \(store.item(id)!.doneWhen) | \(store.problem)")
        store.run(id)
        _ = await until(150) { store.runningID == nil }
        for block in store.item(id)!.blocks { note(nil, store.item(id)!.name(of: block.id), "\(block.state.rawValue): \(block.note)") }
        note(nil, "result", store.item(id)!.lastResult)
    }

    private static func rules() {
        for (label, risky) in [("Send", true), ("Buy now", true), ("Delete…", true), ("Don’t Save", true), ("", true), ("Bold", false), ("Sender name", false), ("Next month", false)] {
            note(ScreenRules.needsOK(label: label, role: "AXButton") == risky, "asks before “\(label)”: \(risky)")
        }
        for (label, care) in [("Continue", ScreenRules.Care.unclear), ("", .unclear), ("Send", .ask), ("Delete", .ask), ("Bold", .none), ("Pay and continue", .ask)] {
            note(ScreenRules.care(label: label, role: "AXButton") == care, "“\(label)” is for: \(care)")
        }
        for (key, care) in [("b", ScreenRules.Care.unclear), ("Return", .ask), ("cmd+q", .ask), ("cmd+c", .none), ("cmd+delete", .ask)] {
            note(ScreenRules.key(key).map(ScreenRules.care) == care, "key \(key) is for: \(care)")
        }
        for (words, begins) in [("Hey, open Google Chrome", true), ("can you open Safari and", true), ("I went to open a shop", false), ("open", false), ("so I told them to open it", false)] {
            note(SpokenCommand.isBeginning(words) == begins, "“\(words)” starts early: \(begins)")
        }
        for (words, coding) in [("fix the bug in cart.py", true), ("open Chrome and search for pizza", false), ("build me a to-do web page", true), ("write a note to Sam", false)] {
            note(SpokenCommand.mayBeCoding(words) == coding, "“\(words)” may be coding: \(coding)")
        }
        note(ScreenFeed.isHidden("com.1password.1password") && ScreenFeed.isHidden("com.apple.Passwords") && !ScreenFeed.isHidden("com.google.Chrome"), "password apps stay out of the live picture")
        func plain(_ w: Int, _ h: Int, _ grey: CGFloat) -> CGImage {
            let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            c.setFillColor(gray: grey, alpha: 1); c.fill(CGRect(x: 0, y: 0, width: w, height: h)); return c.makeImage()!
        }
        let tiled = ScreenFeed.tile(plain(1280, 800, 0.2), [plain(400, 250, 0.9), plain(400, 250, 0.6)])
        note(tiled?.width == 1680 && tiled?.height == 800, "other displays go beside the main one")
        for (label, near, request, serious) in [("Send", "", "check my mail", true), ("Send", "", "send the mail to Sam", false), ("Pay now", "", "pay my bill", true), ("Continue", "Card number | CVV", "go on", true),
                                                ("Continue", "We use cookies", "open the site", false), ("Submit", "", "solve this and submit it", false), ("Sort", "", "sort them", false), ("", "", "draw a box", false), ("Delete", "", "clean up my files", true)] {
            note(ScreenRules.isSerious(label: label, near: near, request: request) == serious, "“\(label)” for “\(request)” asks: \(serious)")
        }
        for (words, quits) in [("Okay, close this application, close this Autobot", true), ("quit Autobots", true), ("close the Autobots tab in Chrome", false), ("don't close Autobots", false)] {
            note(SpokenCommand.isQuit(words) == quits, "“\(words)” quits: \(quits)")
        }
        for (words, stops) in [("Stop.", true), ("Okay, stop it now", true), ("stop the server when it's done", false), ("don't stop", false), ("please", false)] {
            note(SpokenCommand.isStop(words) == stops, "“\(words)” stops: \(stops)")
        }
        for (key, harmless) in [("cmd+a", true), ("Tab", true), ("cmd+q", false), ("cmd+delete", false), ("cmd+shift+z", false), ("Return", false)] {
            note(ScreenRules.key(key).map(ScreenRules.isHarmless) == harmless, "key \(key) is harmless: \(harmless)")
        }
        for (app, words, named) in [("Google Chrome", "hey open chrome and search cats", true), ("Google Chrome", "google the weather", false), ("Mail", "open Chrome", false), ("TextEdit", "Open TextEdit", true)] {
            note(ScreenRules.isNamed(app, in: words) == named, "“\(words)” names \(app): \(named)")
        }
        for (label, value, safe) in [("Address and search bar", "best pizza", true), ("Address and search bar", "javascript:alert(1)", false), ("Message", "hi", false), ("Email address", "a@b.c", false), ("Search", "shoes", true)] {
            note(ScreenRules.returnIsSafe(bundleID: "com.google.Chrome", role: "AXTextField", label: label, value: value) == safe, "Return in “\(label)” with “\(value)” is safe: \(safe)")
        }
        note(ScreenRules.isClosed("com.apple.Terminal") && ScreenRules.isClosed("app.autobots.mac") && !ScreenRules.isClosed("com.apple.TextEdit"), "closed apps")
    }

    // MARK: Real work

    private static func work(_ vm: AppModel, project: String, input: String, mode: String) async {
        let agent = vm.agent
        vm.audioMonitor.injecting = true
        agent.usesOtherApps = ["--apps", "--live"].contains(mode)
        agent.use(project: URL(fileURLWithPath: project))
        vm.startApplication()
        guard await until(40, { agent.isConnected }) else { return note(false, "connected to the agent") }
        if ["--say", "--live"].contains(mode) {
            guard await until(20, { vm.liveService.isConnected }) else { return note(false, "listening") }
            if mode == "--live" {
                guard await until(25, { agent.live.state == .on }) else { return note(false, "live", agent.live.problem) }
                note(true, "live is on")
                await wait(1.5)
                note(await until(6) { vm.audioMonitor.isRunning }, "the mic runs with echo cancelling")
            }
            await play(input, vm)
        } else {
            agent.submit(input)
        }
        note(await until(30) { agent.isRunning }, "the task started")
        var cover: NSPanel?
        if CommandLine.arguments.contains("--cover"), let screen = NSScreen.main {
            // Like the clear windows some apps keep over the whole screen.
            let clear = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            clear.isOpaque = false; clear.backgroundColor = .clear; clear.level = .statusBar; clear.ignoresMouseEvents = true
            clear.orderFrontRegardless(); cover = clear
        }
        defer { cover?.orderOut(nil) }
        var places: [CGPoint] = []
        let track = Task { @MainActor in while !Task.isCancelled { if let place = agent.cursorPlace, place != places.last { places.append(place) }; await wait(0.03) } }
        defer { track.cancel() }
        var asked = 0
        let ended = await until(400) {
            if agent.isWaitingForApproval { asked += 1; agent.answerLatest(true) }
            return !agent.isRunning
        }
        await wait(0.8); snap(side, "task")
        for item in agent.items {
            switch item.content {
            case .request(let text, _): note(nil, "request", text)
            case .tool(let tool): note(nil, "step", "\(tool.title) → \(tool.ok.map { $0 ? "ok" : "failed: " + tool.output.prefix(160) } ?? "?")")
            case .approval(let approval): note(nil, "asked", approval.title)
            case .problem(let text): note(false, "problem", text)
            case .result(let result): note(result.ok, "result", result.summary + " " + result.missing.joined(separator: "; ") + " files: \(result.files)")
            default: break
            }
        }
        note(ended, "the task ended", "questions: \(asked)")
        note(places.count > 20, "the cursor was seen moving", "\(places.count) places")
    }

    /// Feeds a recording in at the speed it was spoken, with silence after it.
    private static func play(_ path: String, _ vm: AppModel) async {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return note(false, "sound file") }
        let format = file.processingFormat, size = AVAudioFrameCount(format.sampleRate / 20)
        var began = false
        for step in 0..<Int(Double(file.length) / Double(size) + 60) {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: size) else { return }
            if file.framePosition < file.length { try? file.read(into: buffer, frameCount: size) } else { buffer.frameLength = size }
            vm.audioMonitor.inject(buffer)
            if vm.agent.isRunning, !began { began = true; note(nil, "began", file.framePosition < file.length ? "while still talking" : "after the last word") }
            if step > 20, vm.agent.isRunning, vm.agent.live.state != .on, file.framePosition >= file.length { return }
            await wait(0.05)
        }
    }
}
#endif
