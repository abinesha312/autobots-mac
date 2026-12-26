import SwiftUI

/// The small floating panel: one bar to talk or type, and under it only what matters now.
/// Everything else opens with the arrow.
struct SideView: View {
    @ObservedObject var viewModel: AppModel
    @ObservedObject var agent: AgentStore
    @ObservedObject var audio: AudioMonitor
    @ObservedObject var presentation: PanelPresentation
    @ObservedObject var live: LiveLink
    @ObservedObject var workflows: WorkflowStore
    @State private var words = ""

    var body: some View {
        VStack(spacing: 6) {
            if presentation.layout.opensUp { below; if viewModel.hasBar { bar } } else { if viewModel.hasBar { bar }; below }
        }
        .frame(width: presentation.layout.frame.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { box in
            Color.clear.onAppear { viewModel.panelHeight = box.size.height }.onChange(of: box.size.height) { viewModel.panelHeight = $1 }
        })
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: presentation.layout.opensUp ? .bottom : .top)
        .scaleEffect(presentation.isOpen ? 1 : 0.9, anchor: .top)
        .opacity(presentation.isOpen ? 1 : 0)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: presentation.isOpen)
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
    }

    /// Strength of the outline: full down to 40% background, then fading out with it.
    private var edges: Double { min(1, viewModel.panelOpacity / 0.4) }

    // MARK: Bar

    private var bar: some View {
        HStack(spacing: 6) {
            Button { viewModel.pressMic() } label: {
                Group {
                    if viewModel.isPlaying, !viewModel.micMuted { Waveform(monitor: viewModel.audioMonitor) } else { Image(systemName: "mic.fill").font(.system(size: 13, weight: .semibold)) }
                }
                .foregroundStyle(viewModel.isPlaying && !viewModel.micMuted ? Color.navy : .cream)
                .frame(width: 32, height: 32)
                .background(Circle().fill(viewModel.isPlaying && !viewModel.micMuted ? Color.action : Color.cream.opacity(0.14)))
            }
            .buttonStyle(.plain)
            .help(viewModel.isPlaying && !viewModel.micMuted ? "Stop listening (⌃⌥L)" : "Talk (⌃⌥L)")
            .accessibilityLabel(viewModel.isPlaying && !viewModel.micMuted ? "Stop listening" : "Talk")
            PanelTextField(text: $words, placeholder: line, onSubmit: send).frame(height: 20)
            if agent.isRunning {
                Button { viewModel.stopEverything() } label: {
                    Image(systemName: "stop.fill").font(.system(size: 10, weight: .bold)).foregroundStyle(Color.navy)
                        .frame(width: 26, height: 26).background(Circle().fill(Color.coral))
                }
                .buttonStyle(.plain)
                .help("Stop this (⌃⌥X). Esc twice also closes Autobots.")
                .accessibilityLabel("Stop")
            }
            BarButton(symbol: viewModel.showsDetails ? "chevron.up" : "chevron.down", help: "Steps (⌃⌥F)") { viewModel.showsDetails.toggle() }
            BarMenu(symbol: "ellipsis", help: "More") { MoreMenu(viewModel: viewModel) }
        }
        .padding(.leading, 7).padding(.trailing, 9)
        .frame(height: PanelLayout.barHeight)
        .background(Capsule().fill(Color.panel).opacity(viewModel.panelOpacity)
            .contentShape(Capsule()).gesture(PanelDrag(viewModel: viewModel).gesture))
        .overlay(Capsule().strokeBorder(Color.cream.opacity(0.2 * edges)).allowsHitTesting(false))
        .modifier(TextEdge(strength: 1 - edges))
    }

    /// What the empty text box says: what is going on, or what you can do.
    private var line: String {
        if let notice = warning { return notice }
        if viewModel.isTyping { return agent.isRunning ? "Add or change something…" : "What should I do?" }
        if agent.isPaused { return "You're in control…" }
        if !agent.hearing.isEmpty, !agent.isRunning || !agent.isWaitingForApproval { return "“" + agent.hearing.suffix(60) + "”" }
        if agent.isRunning { return agent.status.isEmpty ? "Working…" : agent.status }
        if agent.isSorting { return "Starting…" }
        if !agent.isConnected { return "Connecting…" }
        guard viewModel.isPlaying else { return "Talk or type…" }
        if viewModel.micMuted { return "Muted. Type, or unmute with ⌃⌥M" }
        if agent.usesLive, live.state == .starting { return "Going live…" }
        return audio.isRunning ? (live.state == .on ? "Live. Just talk…" : "Listening…") : "Starting the mic…"
    }

    private func send() {
        agent.submit(words)
        words = ""
        viewModel.showsBar = false
    }

    // MARK: Under the bar

    @ViewBuilder private var below: some View {
        if viewModel.workflows.card != nil { WorkflowCard(store: viewModel.workflows).modifier(Bubble(opacity: 1)) }
        if viewModel.showsOpacity { OpacityStrip(viewModel: viewModel).frame(height: 32).modifier(Bubble(opacity: 1)) }
        if viewModel.showsDetails {
            details.frame(height: 380).padding(10).modifier(Bubble(opacity: viewModel.panelOpacity))
        } else if agent.waitingTask != nil {
            FolderQuestion(agent: agent)
        } else {
            if !agent.attachments.isEmpty { AttachedScreens(agent: agent).padding(8).modifier(Bubble(opacity: viewModel.panelOpacity)) }
            if let item = agent.highlight {
                AgentCard(item: item, agent: agent, size: size, isSmall: true)
                    .padding(isPlain(item) ? 12 : 0)
                    .modifier(Bubble(opacity: viewModel.panelOpacity))
                    .overlay(alignment: .topTrailing) { if agent.canDismiss { CloseButton { agent.dismiss() } } }
            }
        }
    }

    private var size: CGFloat { min(max(viewModel.textSize - 2, 11), 22) }

    /// Entries without a box of their own.
    private func isPlain(_ item: AgentItem) -> Bool { if case .say = item.content { true } else { false } }

    private var details: some View {
        VStack(spacing: 6) {
            ProjectMenu(agent: agent)
            AgentView(viewModel: viewModel, agent: agent)
        }
    }

    private var warning: String? {
        if let notice = viewModel.notice { return notice }
        if viewModel.isPlaying, viewModel.micDenied { return "Can't hear you: allow the Microphone in System Settings" }
        return nil
    }

}

/// The project folder: the only place where files may change.
private struct ProjectMenu: View {
    @ObservedObject var agent: AgentStore

    var body: some View {
        Menu {
            ForEach(agent.recentProjects, id: \.path) { url in
                Toggle(url.lastPathComponent, isOn: Binding { url.path == agent.project?.path } set: { _ in agent.use(project: url) })
            }
            Divider()
            Button("Choose Folder…") { agent.chooseProject() }
            Button("New Empty Folder") { agent.newProject() }
            if let project = agent.project { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([project]) } }
        } label: {
            Label(agent.project?.lastPathComponent ?? "Choose project", systemImage: "folder.fill")
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .modifier(MenuPill())
        .help(agent.project?.path ?? "The only folder where files may change")
        .disabled(agent.isRunning)
    }
}

private struct MenuPill: ViewModifier {
    func body(content: Content) -> some View {
        content.font(.system(size: 11, weight: .medium)).foregroundStyle(Color.quiet).lineLimit(1)
            .padding(.horizontal, 9).frame(maxWidth: .infinity, alignment: .leading).frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.cream.opacity(0.08)))
    }
}

/// Drag the bar to put the panel anywhere.
private struct PanelDrag {
    let viewModel: AppModel
    private static var start: (mouse: NSPoint, place: CGPoint)?

    var gesture: some Gesture {
        // The panel moves with the pointer, so its own coordinates would jump: the screen's are used.
        DragGesture(minimumDistance: 4)
            .onChanged { _ in
                let mouse = NSEvent.mouseLocation
                guard let area = NSScreen.screens.first(where: { $0.frame.contains(mouse) })?.visibleFrame else { return }
                if Self.start == nil { Self.start = (mouse, viewModel.place) }
                guard let start = Self.start else { return }
                viewModel.place = CGPoint(x: min(max(start.place.x + (mouse.x - start.mouse.x) / area.width, 0), 1),
                                          y: min(max(start.place.y - (mouse.y - start.mouse.y) / area.height, 0), 1))
            }
            .onEnded { _ in Self.start = nil }
    }
}

/// The rounded card under the bar.
private struct Bubble: ViewModifier {
    let opacity: Double
    func body(content: Content) -> some View {
        content.frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.panel).opacity(opacity))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.cream.opacity(0.14)).allowsHitTesting(false))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct CloseButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(Color.cream.opacity(0.7))
                .frame(width: 18, height: 18).background(Circle().fill(Color.cream.opacity(0.14))).contentShape(Circle())
        }
        .buttonStyle(.plain).padding(7).accessibilityLabel("Close")
    }
}

/// Bars that move with your voice.
private struct Waveform: View {
    @ObservedObject var monitor: AudioMonitor
    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(Array([0.55, 1, 0.75, 0.45].enumerated()), id: \.offset) { _, part in
                Capsule().frame(width: 2.5, height: 4 + min(14, CGFloat(monitor.level) * 260) * part)
            }
        }
        .animation(.easeOut(duration: 0.1), value: monitor.level)
    }
}

/// Without a background, a dark edge keeps the text readable on light windows.
private struct TextEdge: ViewModifier {
    let strength: Double
    func body(content: Content) -> some View {
        content
            .shadow(color: .black.opacity(strength), radius: 0.8)
            .shadow(color: .black.opacity(0.9 * strength), radius: 1.5)
            .shadow(color: .black.opacity(0.6 * strength), radius: 4)
    }
}

private struct BarButton: View {
    let symbol: String
    var tint: Color?
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(hovering ? Color.cream : tint ?? Color.quiet)
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.cream.opacity(hovering ? 0.12 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct BarMenu<Items: View>: View {
    let symbol: String
    var tint: Color?
    let help: String
    @ViewBuilder let items: () -> Items
    @State private var hovering = false

    var body: some View {
        Menu(content: items) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(hovering ? Color.cream : tint ?? Color.quiet)
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.cream.opacity(hovering ? 0.12 : 0)))
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .frame(width: 24, height: 24)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Everything that has no button of its own. Also in the menu bar.
struct MoreMenu: View {
    @ObservedObject var viewModel: AppModel

    var body: some View {
        Toggle("Hidden from Screen Sharing", isOn: $viewModel.hidesFromSharing)
        Button("Type a Task (⌘D)") { viewModel.typeTask() }
        LiveChoice(viewModel: viewModel, agent: viewModel.agent)
        Toggle("Steps (⌃⌥F)", isOn: Binding { viewModel.showsDetails } set: { if $0 { viewModel.showPanel() }; viewModel.showsDetails = $0 })
        Button("Add This Screen (⌃⌥S)") { viewModel.agent.attachScreen() }
        Button(viewModel.micMuted ? "Unmute Mic (⌃⌥M)" : "Mute Mic (⌃⌥M)") { viewModel.toggleMic() }
        Toggle("Let Clicks Through (⌃⌥T)", isOn: $viewModel.clicksPassThrough)
        Toggle("Background Opacity", isOn: $viewModel.showsOpacity)
        Divider()
        Button("Clear Agent Steps") { viewModel.agent.clear() }
        Divider()
        Button("Settings… (⌥Space)") { viewModel.openSettings?() }
        Button("Keyboard Shortcuts…") { viewModel.open(settings: .shortcuts) }
        Divider()
        Button("Stop and Close (⌃⌥Space)") { viewModel.closePanel() }
        Button("Quit Autobots") { NSApp.terminate(nil) }
    }
}

/// Live voice on or off. Choosing it also starts listening.
private struct LiveChoice: View {
    let viewModel: AppModel
    @ObservedObject var agent: AgentStore
    var body: some View {
        Toggle("Live Voice", isOn: Binding { agent.usesLive } set: { agent.usesLive = $0; if $0 { viewModel.talk() } })
    }
}

/// How much of the desktop shows through the panel. Text always stays solid.
private struct OpacityStrip: View {
    @ObservedObject var viewModel: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "circle.dotted")
            Slider(value: $viewModel.panelOpacity, in: AppModel.opacityRange)
                .controlSize(.mini)
                .tint(.brand)
                .accessibilityLabel("Background opacity")
            Image(systemName: "circle.fill")
            Text("\(Int((viewModel.panelOpacity * 100).rounded()))%")
                .monospacedDigit()
                .frame(width: 34, alignment: .trailing)
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(Color.cream.opacity(0.8))
        .padding(.horizontal, 20)
    }
}
