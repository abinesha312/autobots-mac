import SwiftUI

/// The Agent tab: what you asked and each step taken.
struct AgentView: View {
    @ObservedObject var viewModel: AppModel
    @ObservedObject var agent: AgentStore
    private var size: CGFloat { min(max(viewModel.textSize - 3, 11), 20) }

    var body: some View {
        if agent.items.isEmpty {
            Text("Steps show up here. Try “Show me how to add a table in Notes”, or “Build a small to-do web page and test it”.")
                .font(.system(size: 12)).foregroundStyle(Color.cream.opacity(0.6)).multilineTextAlignment(.center)
                .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            timeline
        }
    }

    private var timeline: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(agent.items) { AgentCard(item: $0, agent: agent, size: size).id($0.id) }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.vertical, 6)
            }
            .scrollIndicators(viewModel.showsScrollBar ? .visible : .hidden)
            .defaultScrollAnchor(.bottom)
            .onChange(of: agent.items.count) { withAnimation(.easeOut(duration: 0.2)) { reader.scrollTo("end", anchor: .bottom) } }
        }
    }
}

/// Asks where a coding task should happen.
struct FolderQuestion: View {
    @ObservedObject var agent: AgentStore
    private let size: CGFloat = 13

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Where should I work?").font(.system(size: size, weight: .semibold))
            Text(agent.waitingTask ?? "").font(.system(size: size - 1)).foregroundStyle(Color.cream.opacity(0.7)).lineLimit(3)
            HStack {
                Button("Choose Folder…") { agent.chooseProject() }.buttonStyle(ChipStyle(on: true))
                Button("New Empty Folder") { agent.newProject() }.buttonStyle(ChipStyle())
                Spacer()
                Button("Cancel") { agent.forgetWaitingTask() }.buttonStyle(ChipStyle())
            }
            .font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(Color.cream)
        .cardBackground(.cue)
    }
}

/// Screens that go with the next task.
struct AttachedScreens: View {
    @ObservedObject var agent: AgentStore

    var body: some View {
        HStack(spacing: 6) {
            ForEach(agent.attachments) { screen in
                Image(nsImage: screen.thumbnail).resizable().aspectRatio(contentMode: .fit).frame(height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .overlay(alignment: .topTrailing) {
                        Button { agent.removeAttachment(screen.id) } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(Color.cream, .black.opacity(0.7))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove this screen")
                    }
            }
            Text("Goes with your next task").font(.system(size: 10.5)).foregroundStyle(Color.cream.opacity(0.6))
            Spacer(minLength: 0)
        }
    }
}

private extension View {
    /// The box around a card, with a coloured edge when it needs attention.
    func cardBackground(_ edge: Color? = nil) -> some View {
        padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color.cream.opacity(0.07)))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(edge?.opacity(0.7) ?? Color.cream.opacity(0.08)))
    }
}

/// One entry of the timeline.
struct AgentCard: View {
    let item: AgentItem
    @ObservedObject var agent: AgentStore
    let size: CGFloat
    /// In the small panel, long texts scroll and extras are left out.
    var isSmall = false
    @State private var isOpen = false

    var body: some View {
        switch item.content {
        case .request(let text, let pictures):
            VStack(alignment: .trailing, spacing: 3) {
                Text(text).font(.system(size: size)).foregroundStyle(Color.navy).textSelection(.enabled)
                if pictures > 0 { Label("\(pictures)", systemImage: "photo").font(.system(size: 10)).foregroundStyle(Color.navy.opacity(0.8)) }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color.action))
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 40)
        case .plan(let title, let steps, let checks): plan(title, steps, checks)
        case .say(let text):
            Text(styled(text)).font(.system(size: size)).foregroundStyle(Color.cream.opacity(0.9)).textSelection(.enabled).lineLimit(isSmall ? 6 : nil).frame(maxWidth: .infinity, alignment: .leading)
        case .tool(let tool): self.tool(tool)
        case .approval(let approval): self.approval(approval)
        case .question(let text):
            VStack(alignment: .leading, spacing: 5) {
                Label(text, systemImage: "questionmark.bubble.fill").font(.system(size: size, weight: .semibold))
                Text("Say or type your answer").font(.system(size: size - 2)).foregroundStyle(Color.cream.opacity(0.6))
            }
            .foregroundStyle(Color.cream)
            .cardBackground(.cue)
        case .check(let ok, let missing):
            VStack(alignment: .leading, spacing: 4) {
                Label(ok ? "Checked: everything asked for is proven" : "The check found something missing",
                      systemImage: ok ? "checkmark.seal.fill" : "exclamationmark.magnifyingglass")
                    .foregroundStyle(ok ? Color.live : .cue)
                    .font(.system(size: size - 1, weight: .medium))
                ForEach(missing, id: \.self) { Text("• " + $0).font(.system(size: size - 2)).foregroundStyle(Color.cream.opacity(0.75)) }
            }
            .padding(.horizontal, 4)
        case .result(let result): self.result(result)
        case .problem(let text):
            Label(text, systemImage: "exclamationmark.triangle.fill").font(.system(size: size - 1)).foregroundStyle(Color.cue).cardBackground(.cue)
        }
    }

    /// Shows **bold** and `code` as such.
    private func styled(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }

    private func plan(_ title: String, _ steps: [AgentItem.Step], _ checks: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: "list.bullet.clipboard").font(.system(size: size, weight: .semibold)).foregroundStyle(Color.cream)
            ForEach(steps) { step in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Group {
                        switch step.state {
                        case "done": Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.live)
                        case "failed": Image(systemName: "xmark.circle.fill").foregroundStyle(Color.bad)
                        case "started": Image(systemName: "circle.dotted.circle").foregroundStyle(Color.brand)
                        default: Image(systemName: "circle").foregroundStyle(Color.cream.opacity(0.35))
                        }
                    }
                    .font(.system(size: size - 2))
                    .accessibilityLabel(step.state.isEmpty ? "Not started" : step.state)
                    Text(step.what).font(.system(size: size - 1)).foregroundStyle(Color.cream.opacity(step.state.isEmpty ? 0.65 : 0.95))
                    Spacer(minLength: 0)
                    if step.place != "code" {
                        Image(systemName: step.place == "browser" ? "globe" : "macwindow").font(.system(size: size - 3)).foregroundStyle(Color.cream.opacity(0.5))
                            .help(step.place == "browser" ? "In the browser" : "In another app")
                    }
                }
            }
            if !checks.isEmpty {
                DisclosureGroup(isExpanded: $isOpen) {
                    ForEach(checks, id: \.self) { Text("• " + $0).font(.system(size: size - 2)).frame(maxWidth: .infinity, alignment: .leading) }
                } label: { Text("What will be checked").font(.system(size: size - 2)) }
                    .foregroundStyle(Color.cream.opacity(0.6))
            }
        }
        .cardBackground()
    }

    private func tool(_ tool: AgentItem.Tool) -> some View {
        let hasMore = !tool.command.isEmpty || !tool.output.isEmpty || !tool.diff.isEmpty
        // Changes and failures are worth seeing without a click.
        let shown = isOpen != (!tool.diff.isEmpty || tool.ok == false && !tool.output.isEmpty)
        return VStack(alignment: .leading, spacing: 6) {
            Button { isOpen.toggle() } label: {
                HStack(spacing: 7) {
                    Image(systemName: symbol(tool.name)).font(.system(size: size - 2)).foregroundStyle(Color.brand).frame(width: size + 3)
                    Text(tool.title).font(.system(size: size - 1, weight: .medium)).foregroundStyle(Color.cream).lineLimit(2).multilineTextAlignment(.leading)
                    Spacer(minLength: 4)
                    if let seconds = tool.seconds, seconds >= 1 { Text("\(Int(seconds)) s").font(.system(size: size - 3).monospacedDigit()).foregroundStyle(Color.cream.opacity(0.5)) }
                    switch tool.ok {
                    case nil: ProgressView().controlSize(.mini)
                    case true?: Image(systemName: "checkmark").foregroundStyle(Color.live).font(.system(size: size - 3, weight: .bold)).accessibilityLabel("Worked")
                    case false?: Image(systemName: "xmark").foregroundStyle(Color.bad).font(.system(size: size - 3, weight: .bold)).accessibilityLabel("Didn't work")
                    }
                    if hasMore { Image(systemName: shown ? "chevron.up" : "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(Color.cream.opacity(0.4)) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if shown, hasMore {
                if !tool.command.isEmpty { code("$ " + tool.command) }
                if !tool.diff.isEmpty { DiffText(diff: tool.diff, size: size - 2) }
                if !tool.output.isEmpty { code(tool.output) }
            }
        }
        .cardBackground()
    }

    private func code(_ text: String) -> some View {
        ScrollView {
            Text(text).font(.system(size: size - 2, design: .monospaced)).foregroundStyle(Color.cream.opacity(0.85)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 180)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func symbol(_ name: String) -> String {
        switch name {
        case "run", "process_output": "terminal"
        case "write_file", "edit_file": "square.and.pencil"
        case "delete_path": "trash"
        case "search": "magnifyingglass"
        case "look": "eye"
        case "open_app", "open_url": "arrow.up.forward.app"
        case "click": "cursorarrow.click"
        case "type_text", "press_key": "keyboard"
        case "scroll": "arrow.up.and.down"
        case "draw": "pencil.and.outline"
        default: "doc.text"
        }
    }

    private func approval(_ approval: AgentItem.Approval) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(approval.title, systemImage: "hand.raised.fill").font(.system(size: size, weight: .semibold)).foregroundStyle(Color.cream)
            if !approval.detail.isEmpty { code(approval.detail) }
            if let answer = approval.answer {
                Text(answer ? "You allowed this" : "Not allowed").font(.system(size: size - 2)).foregroundStyle(answer ? Color.live : .cue)
            } else {
                HStack {
                    Button("Allow (⌃⌥Y)") { agent.answer(item.id, true) }.buttonStyle(ChipStyle(on: true))
                    Button("Don't Allow (⌃⌥D)") { agent.answer(item.id, false) }.buttonStyle(ChipStyle())
                }
                .font(.system(size: 11, weight: .semibold))
            }
        }
        .cardBackground(approval.answer == nil ? .cue : nil)
    }

    private func result(_ result: AgentItem.Result) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !result.isAnswer {
                Label(result.ok ? "Done" : result.stopped ? "Stopped" : "Not finished", systemImage: result.ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .font(.system(size: size + 1, weight: .semibold)).foregroundStyle(result.ok ? Color.live : .cue)
            }
            ScrollView {
                Text(styled(result.summary)).font(.system(size: size)).foregroundStyle(Color.cream).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: isSmall ? 170 : 600).fixedSize(horizontal: false, vertical: true)
            .padding(.trailing, isSmall ? 14 : 0)
            if !result.how.isEmpty { code(result.how) }
            ForEach(result.missing, id: \.self) { Text("• " + $0).font(.system(size: size - 1)).foregroundStyle(Color.cue) }
            if !result.files.isEmpty {
                Text("Changed: " + result.files.prefix(8).joined(separator: ", ") + (result.files.count > 8 ? " and \(result.files.count - 8) more" : ""))
                    .font(.system(size: size - 2)).foregroundStyle(Color.cream.opacity(0.6))
                HStack {
                    if let undone = result.undone {
                        Text(undone).font(.system(size: size - 2)).foregroundStyle(Color.cue)
                    } else {
                        Button("Undo") { agent.undo(result.task) }.buttonStyle(ChipStyle()).help("Put the files back as they were").disabled(agent.isRunning)
                    }
                    if let project = agent.project {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([project]) }.buttonStyle(ChipStyle())
                    }
                }
                .font(.system(size: 11, weight: .semibold))
            }
            if result.tokens > 0, !isSmall {
                Text("\(result.seconds / 60) min \(result.seconds % 60) s · \(result.tokens.formatted()) tokens").font(.system(size: size - 3)).foregroundStyle(Color.cream.opacity(0.45))
            }
        }
        .cardBackground(result.isAnswer ? nil : result.ok ? .live : .cue)
    }
}

/// A file's changes: added lines light, removed lines coral.
private struct DiffText: View {
    let diff: String
    let size: CGFloat

    private var text: AttributedString {
        let lines = diff.split(separator: "\n", omittingEmptySubsequences: false)
        var all = AttributedString()
        for line in lines.prefix(160) where !line.hasPrefix("+++") && !line.hasPrefix("---") || line.hasPrefix("+++ deleted") {
            var part = AttributedString(line + "\n")
            part.foregroundColor = line.hasPrefix("+") ? .live : line.hasPrefix("-") ? .bad : Color.cream.opacity(0.6)
            all += part
        }
        if lines.count > 160 { all += AttributedString("… \(lines.count - 160) more lines") }
        return all
    }

    var body: some View {
        ScrollView {
            Text(text).font(.system(size: size, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 220)
        .fixedSize(horizontal: false, vertical: true)
    }
}
