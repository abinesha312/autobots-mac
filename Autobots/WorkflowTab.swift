import SwiftUI

/// My Task: the list of workflows, or the one that is open.
struct WorkflowTab: View {
    @ObservedObject var store: WorkflowStore
    @ObservedObject var agent: AgentStore

    var body: some View {
        if let item = store.item(store.openID) { WorkflowEditor(store: store, item: item).id(item.id) } else { list }
    }

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Button { store.add() } label: { Label("New workflow", systemImage: "plus") }.buttonStyle(PillStyle(strong: true))
                if store.items.isEmpty {
                    Note("Nothing here yet. A workflow has a Start, as many tasks as you like, and an End. For example: every day at 9, open Mail, read the new messages and write a short summary in Notes.")
                        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.navy.opacity(0.055)))
                }
                ForEach(store.items) { WorkflowRow(store: store, item: $0) }
            }
            .padding(.horizontal, 24).padding(.bottom, 24)
        }
    }
}

private struct WorkflowRow: View {
    @ObservedObject var store: WorkflowStore
    let item: Workflow

    var body: some View {
        HStack(spacing: 12) {
            Button { store.openID = item.id } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title).font(.system(size: 14, weight: .bold, design: .rounded))
                    Note("\(item.tasks.count) task\(item.tasks.count == 1 ? "" : "s") · \(item.schedule.summary)")
                    ResultLine(store: store, item: item)
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityHint("Opens this workflow")
            WorkflowButtons(store: store, item: item)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.navy.opacity(0.055)))
    }
}

/// When it runs next, and how the last run went.
private struct ResultLine: View {
    @ObservedObject var store: WorkflowStore
    let item: Workflow

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let next = store.next[item.id] { Note("Next: \(next.formatted(.dateTime.weekday().day().month().hour().minute()))") }
            if store.runningID == item.id { Note("Running now") } else if !item.lastResult.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: item.lastFailed ? "exclamationmark.circle.fill" : "checkmark.circle.fill").font(.system(size: 10))
                    Text(item.lastResult).font(.system(size: 11.5, weight: .medium)).lineLimit(2)
                }
            }
        }
    }
}

/// Run or stop, and delete after asking.
private struct WorkflowButtons: View {
    @ObservedObject var store: WorkflowStore
    let item: Workflow
    @State private var asksDelete = false

    var body: some View {
        HStack(spacing: 6) {
            if store.runningID == item.id {
                Button { store.owner?.stopEverything() } label: { Label("Stop", systemImage: "stop.fill") }.buttonStyle(PillStyle(strong: true))
            } else {
                Button { store.run(item.id) } label: { Label("Run", systemImage: "play.fill") }.buttonStyle(PillStyle(strong: true))
                    .disabled(item.missing != nil || store.runningID != nil).help(item.missing ?? "Run all tasks now")
            }
            Button { asksDelete = true } label: { Image(systemName: "trash") }.buttonStyle(PillStyle()).help("Delete").accessibilityLabel("Delete \(item.title)")
        }
        .fixedSize()
        .confirmationDialog("Delete “\(item.title)”?", isPresented: $asksDelete) {
            Button("Delete", role: .destructive) { store.delete(item.id) }
        } message: { Text("Its tasks and times are deleted too. This can't be undone.") }
    }
}

/// One workflow: the boxes on the left, and what is in the chosen one on the right.
private struct WorkflowEditor: View {
    @ObservedObject var store: WorkflowStore
    let item: Workflow
    @State private var chosen: UUID?

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Button { store.openID = nil } label: { Image(systemName: "chevron.left") }.buttonStyle(PillStyle()).help("All workflows").accessibilityLabel("All workflows")
                TextField("Name", text: Binding { item.title } set: { new in store.update(item.id) { $0.title = new } })
                    .textFieldStyle(.plain).font(.system(size: 14, weight: .semibold)).padding(.horizontal, 10).frame(height: 30).background(Field())
                WorkflowButtons(store: store, item: item)
            }
            HStack(alignment: .top, spacing: 14) {
                canvas.frame(width: 214)
                ScrollView { detail.frame(maxWidth: .infinity, alignment: .leading).padding(16) }
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.navy.opacity(0.055)))
            }
        }
        .padding(.horizontal, 24).padding(.bottom, 20)
        .onAppear { chosen = item.start?.id ?? item.tasks.first?.id }
    }

    // MARK: Boxes

    private var canvas: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                piece("Start", "play.fill", "new:start", off: item.start != nil)
                piece("Task", "plus", "new:task", off: false)
                piece("End", "flag.checkered", "new:end", off: item.end != nil)
            }
            ScrollView {
                VStack(spacing: 0) {
                    if let start = item.start { box(start, icon: "play.fill", index: 0); arrow }
                    ForEach(Array(item.tasks.enumerated()), id: \.element.id) { index, task in
                        box(task, icon: nil, index: index).draggable("move:" + task.id.uuidString)
                        if index < item.tasks.count - 1 || item.end != nil { arrow }
                    }
                    if let end = item.end { box(end, icon: "flag.checkered", index: item.tasks.count) }
                    if let missing = item.missing { Note(item.blocks.isEmpty ? "Drag Start, Task and End here. A click adds them too." : missing + ".").multilineTextAlignment(.center).padding(.top, 14) }
                }
                .padding(12).frame(maxWidth: .infinity)
            }
            .frame(maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.navy.opacity(0.055)))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.navy.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: item.missing == nil ? [] : [5, 4])))
            .dropDestination(for: String.self) { things, _ in drop(things.first, at: item.tasks.count) }
        }
    }

    private var arrow: some View {
        VStack(spacing: -3) {
            Rectangle().fill(Color.navy.opacity(0.35)).frame(width: 1.5, height: 11)
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(Color.navy.opacity(0.5))
        }
        .padding(.vertical, 2).accessibilityHidden(true)
    }

    private func piece(_ name: String, _ icon: String, _ thing: String, off: Bool) -> some View {
        Button { _ = drop(thing, at: item.tasks.count) } label: {
            Label(name, systemImage: icon).font(.system(size: 11.5, weight: .semibold)).frame(maxWidth: .infinity).frame(height: 28)
                .background(Capsule().fill(Color.navy.opacity(0.12))).contentShape(Capsule())
        }
        .buttonStyle(.plain).draggable(thing).disabled(off).opacity(off ? 0.4 : 1)
        .help(off ? "Already there" : "Drag it below, or click").accessibilityLabel("Add \(name)")
    }

    private func box(_ block: WorkflowBlock, icon: String?, index: Int) -> some View {
        let isChosen = chosen == block.id, isTask = icon == nil
        let words = block.id == item.start?.id && block.isEmpty ? item.schedule.summary
            : block.id == item.end?.id && block.isEmpty ? (item.doneWhen.isEmpty ? "Finish" : item.doneWhen)
            : block.text.trimmed.isEmpty ? (block.steps.first ?? "Nothing written yet") : block.text.trimmed
        return Button { chosen = block.id } label: {
            HStack(alignment: .top, spacing: 8) {
                Group { if let icon { Image(systemName: icon).font(.system(size: 9, weight: .bold)) } else { Text("\(index + 1)").font(.system(size: 11, weight: .bold)) } }
                    .foregroundStyle(isTask ? Color.cream : .navy).frame(width: 20, height: 20).background(Circle().fill(isTask ? Color.navy : .coral))
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.name(of: block.id)).font(.system(size: 12, weight: .semibold))
                    Text(words).font(.system(size: 11)).foregroundStyle(Color.navy.opacity(0.7)).lineLimit(2)
                }
                Spacer(minLength: 0)
                StateMark(state: block.state)
            }
            .padding(9).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.cream))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(isChosen ? Color.coral : Color.navy.opacity(0.2), lineWidth: isChosen ? 2 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(isChosen ? .isSelected : [])
        // On the upper half of a task it goes before it, on the lower half after it.
        .dropDestination(for: String.self) { things, place in drop(things.first, at: isTask && place.y > 28 ? index + 1 : index) }
    }

    /// Adds or moves what was dropped. Start and End always go to their own ends.
    private func drop(_ thing: String?, at index: Int) -> Bool {
        guard let thing else { return false }
        var added: UUID?
        store.update(item.id) { item in
            switch thing {
            case "new:start" where item.start == nil: item.start = WorkflowBlock(); added = item.start?.id
            case "new:end" where item.end == nil: item.end = WorkflowBlock(); added = item.end?.id
            case "new:task": item.place(task: nil, at: index); added = item.tasks[min(index, item.tasks.count - 1)].id
            default:
                guard thing.hasPrefix("move:"), let id = UUID(uuidString: String(thing.dropFirst(5))), item.tasks.contains(where: { $0.id == id }) else { return }
                item.place(task: id, at: index); added = id
            }
        }
        if let added { chosen = added }
        return added != nil
    }

    // MARK: The chosen box

    @ViewBuilder private var detail: some View {
        if let block = item.blocks.first(where: { $0.id == chosen }) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(item.name(of: block.id)).font(.system(size: 15, weight: .bold, design: .rounded))
                    Spacer()
                    order(block)
                    Button { remove(block.id) } label: { Image(systemName: "trash") }.buttonStyle(PillStyle()).help("Remove this box").accessibilityLabel("Remove \(item.name(of: block.id))")
                }
                if block.id == item.start?.id { startDetail(block) } else if block.id == item.end?.id { endDetail(block) } else { taskDetail(block) }
                if !block.note.isEmpty {
                    Line()
                    Text(block.state == .failed ? "Why it stopped" : "Last result").font(.system(size: 12, weight: .semibold))
                    Text(block.note).font(.system(size: 12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(store.runningID == item.id)
        } else { Note("Choose a box to see what it does.") }
    }

    @ViewBuilder private func order(_ block: WorkflowBlock) -> some View {
        if let index = item.tasks.firstIndex(where: { $0.id == block.id }), item.tasks.count > 1 {
            Button { _ = drop("move:" + block.id.uuidString, at: index - 1) } label: { Image(systemName: "arrow.up") }.buttonStyle(PillStyle()).disabled(index == 0).accessibilityLabel("Move up")
            Button { _ = drop("move:" + block.id.uuidString, at: index + 2) } label: { Image(systemName: "arrow.down") }.buttonStyle(PillStyle()).disabled(index == item.tasks.count - 1).accessibilityLabel("Move down")
        }
    }

    @ViewBuilder private func startDetail(_ block: WorkflowBlock) -> some View {
        Picker("How often", selection: schedule(\.kind)) {
            Text("When I press Run").tag(WorkflowSchedule.Kind.manual)
            Text("Once").tag(WorkflowSchedule.Kind.once)
            Text("Every day").tag(WorkflowSchedule.Kind.daily)
            Text("Monday to Friday").tag(WorkflowSchedule.Kind.weekdays)
            Text("On chosen days").tag(WorkflowSchedule.Kind.days)
            Text("Every few hours").tag(WorkflowSchedule.Kind.hours)
        }
        if item.schedule.kind == .once { DatePicker("Day", selection: schedule(\.date), in: Calendar.current.startOfDay(for: Date())..., displayedComponents: .date) }
        if item.schedule.kind == .days {
            HStack(spacing: 4) {
                ForEach(1...7, id: \.self) { day in
                    let on = item.schedule.days.contains(day)
                    Button { store.update(item.id) { if on { $0.schedule.days.remove(day) } else { $0.schedule.days.insert(day) } } } label: {
                        Text(Calendar.current.veryShortWeekdaySymbols[day - 1]).font(.system(size: 11.5, weight: .semibold)).frame(width: 27, height: 27)
                            .background(Circle().fill(on ? Color.coral : Color.navy.opacity(0.12))).contentShape(Circle())
                    }
                    .buttonStyle(.plain).accessibilityLabel(Calendar.current.weekdaySymbols[day - 1]).accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
        if item.schedule.kind == .hours {
            Picker("Repeat every", selection: schedule(\.hours)) { ForEach([1, 2, 3, 4, 6, 8, 12], id: \.self) { Text($0 == 1 ? "1 hour" : "\($0) hours").tag($0) } }
        }
        if item.schedule.kind != .manual {
            DatePicker(item.schedule.kind == .hours ? "Counted from" : "Start at", selection: Binding {
                Calendar.current.date(bySettingHour: item.schedule.minute / 60, minute: item.schedule.minute % 60, second: 0, of: Date()) ?? Date()
            } set: { new in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: new)
                store.update(item.id) { $0.schedule.minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0) }
            }, displayedComponents: .hourAndMinute)
            Switch("Start by itself", note: "You get \(WorkflowStore.countdown) seconds to cancel. It is skipped if the Mac is asleep or locked, or Autobots is closed.", isOn: bind(\.isOn))
            if let next = store.next[item.id] { Note("Next: \(next.formatted(date: .complete, time: .shortened))") }
            else if item.isOn { Note("There is no next time. Choose a later one.", strong: true) }
        }
        Line()
        words(block, title: "Do this first (optional)", hint: "For example: open Chrome.", height: 60)
    }

    @ViewBuilder private func taskDetail(_ block: WorkflowBlock) -> some View {
        words(block, title: "What should it do?", hint: "Use your own words. Write “send”, “pay” or “delete” here if it should do that; otherwise it asks you first.", height: 96)
        HStack(spacing: 6) {
            Button { store.writeSteps(item.id, block: block.id) } label: { Label(store.writing == block.id ? "Writing…" : "Turn into steps", systemImage: "list.number") }
                .buttonStyle(PillStyle(strong: true)).disabled(store.writing != nil || block.text.trimmed.isEmpty)
            Button("Run only this") { store.run(item.id, only: block.id) }.buttonStyle(PillStyle()).disabled(block.isEmpty || store.runningID != nil)
        }
        if !store.problem.isEmpty { Note(store.problem, strong: true) }
        if !block.steps.isEmpty {
            Text("Steps").font(.system(size: 12, weight: .semibold))
            ForEach(block.steps.indices, id: \.self) { i in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(i + 1).").font(.system(size: 12).monospacedDigit()).frame(width: 20, alignment: .trailing)
                    TextField("Step", text: Binding { i < block.steps.count ? block.steps[i] : "" } set: { new in
                        store.update(item.id) { $0.edit(block.id) { if i < $0.steps.count { $0.steps[i] = new } } }
                    }, axis: .vertical).textFieldStyle(.plain).font(.system(size: 12.5)).padding(.horizontal, 8).padding(.vertical, 5).background(Field())
                    Button { store.update(item.id) { $0.edit(block.id) { if i < $0.steps.count { $0.steps.remove(at: i) } } } } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).frame(width: 20, height: 20).contentShape(Rectangle()) }
                        .buttonStyle(.plain).accessibilityLabel("Remove step \(i + 1)")
                }
            }
            Button { store.update(item.id) { $0.edit(block.id) { $0.steps.append("") } } } label: { Label("Add a step", systemImage: "plus") }.buttonStyle(PillStyle())
        }
    }

    @ViewBuilder private func endDetail(_ block: WorkflowBlock) -> some View {
        Text("It is done when (optional)").font(.system(size: 12, weight: .semibold))
        TextField("For example: the summary is in Notes", text: bind(\.doneWhen), axis: .vertical).textFieldStyle(.plain).font(.system(size: 13)).padding(8).background(Field())
        Note("It looks at the screen and checks this. If it isn't true, the workflow counts as failed.")
        words(block, title: "Do this last (optional)", hint: "For example: close Mail.", height: 60)
        Line()
        Switch("Show the result", note: "A small card at the top of the screen. A failure is always shown.", isOn: bind(\.showsResult))
    }

    @ViewBuilder private func words(_ block: WorkflowBlock, title: String, hint: String, height: CGFloat) -> some View {
        Text(title).font(.system(size: 12, weight: .semibold))
        TextEditor(text: Binding { block.text } set: { new in store.update(item.id) { $0.edit(block.id) { $0.text = new } } })
            .font(.system(size: 13)).scrollContentBackground(.hidden).padding(6).frame(height: height).background(Field()).accessibilityLabel(title)
        Note(hint)
    }

    private func remove(_ id: UUID) {
        store.update(item.id) { item in
            if item.start?.id == id { item.start = nil } else if item.end?.id == id { item.end = nil } else { item.tasks.removeAll { $0.id == id } }
        }
        chosen = nil
    }

    private func bind<Value>(_ path: WritableKeyPath<Workflow, Value>) -> Binding<Value> {
        Binding { item[keyPath: path] } set: { new in store.update(item.id) { $0[keyPath: path] = new } }
    }

    private func schedule<Value>(_ path: WritableKeyPath<WorkflowSchedule, Value>) -> Binding<Value> {
        Binding { item.schedule[keyPath: path] } set: { new in store.update(item.id) { $0.schedule[keyPath: path] = new } }
    }
}

struct Field: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 9).fill(Color.cream).overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.navy.opacity(0.2)))
    }
}

private struct StateMark: View {
    let state: WorkflowBlock.State
    var body: some View {
        switch state {
        case .idle: EmptyView()
        case .running: ProgressView().controlSize(.mini).accessibilityLabel("Running")
        default:
            Image(systemName: state == .done ? "checkmark.circle.fill" : state == .failed ? "xmark.circle.fill" : state == .waiting ? "clock" : "minus.circle")
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(state == .failed ? Color.coral : Color.navy.opacity(state == .done ? 1 : 0.5)).accessibilityLabel(state.rawValue)
        }
    }
}

/// Says that a workflow is about to start, or how it went.
struct WorkflowCard: View {
    @ObservedObject var store: WorkflowStore

    var body: some View {
        if let card = store.card {
            HStack(alignment: .top, spacing: 10) {
                Bolt().frame(width: 13, height: 20)
                switch card {
                case .starting(let title, let seconds):
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        Text("Starts in \(seconds) seconds").font(.system(size: 12).monospacedDigit()).opacity(0.8)
                    }
                    Spacer(minLength: 0)
                    Button("Cancel") { store.cancelStart() }.buttonStyle(PillStyle(strong: true))
                case .finished(let title, let detail, let ok):
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ok ? "\(title) is done" : "\(title) stopped").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        Text(detail).font(.system(size: 12)).opacity(0.8).lineLimit(6).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Button("Close") { store.closeCard() }.buttonStyle(PillStyle(onNavy: true))
                }
            }
            .foregroundStyle(Color.cream).padding(12)
        }
    }
}
