import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case home, voice, control, tasks, theme, environment, shortcuts

    var id: Self { self }

    var label: String {
        switch self {
        case .home: "Home"
        case .voice: "Voice"
        case .control: "Control"
        case .tasks: "My Task"
        case .theme: "Theme"
        case .environment: "Environment"
        case .shortcuts: "Shortcuts"
        }
    }

    var icon: String {
        switch self {
        case .home: "house.fill"
        case .voice: "mic.fill"
        case .control: "cursorarrow.motionlines"
        case .tasks: "point.topleft.down.to.point.bottomright.curvepath.fill"
        case .theme: "paintpalette.fill"
        case .environment: "key.fill"
        case .shortcuts: "keyboard.fill"
        }
    }

    var note: String {
        switch self {
        case .home: "Start the agent, and see what it may use."
        case .voice: "How it hears you, and whether it talks back."
        case .control: "How it works in your apps, and when it asks."
        case .tasks: "Workflows it runs for you, step by step, when you say or at set times."
        case .theme: "Privacy, and how steps are shown."
        case .environment: "Paste your own keys here, and Autobots works with them."
        case .shortcuts: "They work in any app."
        }
    }
}

struct SettingsView: View {
    @ObservedObject var viewModel: AppModel
    @ObservedObject var agent: AgentStore

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(viewModel.settingsTab.label).font(.system(size: 24, weight: .bold, design: .rounded))
                    Text(viewModel.settingsTab.note).font(.system(size: 12.5)).foregroundStyle(Color.navy.opacity(0.7))
                }
                .padding(.horizontal, 24).padding(.top, 30).padding(.bottom, 14)
                .frame(maxWidth: 820, alignment: .leading)
                page.frame(maxWidth: 820, maxHeight: .infinity, alignment: .top)
            }
            .frame(maxWidth: .infinity)
            .background(Color.cream)
        }
        .frame(minWidth: 680, maxWidth: .infinity, minHeight: 460, maxHeight: .infinity)
        .foregroundStyle(Color.navy)
        .tint(.coral)
        .ignoresSafeArea()
        .environment(\.colorScheme, .light)
        .overlay(alignment: .top) { WorkflowNotice(store: viewModel.workflows).padding(.top, 10) }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 9) {
                Bolt().frame(width: 18, height: 26)
                Text("Autobots").font(.system(size: 16, weight: .bold, design: .rounded))
            }
            .padding(.bottom, 18).padding(.leading, 4)
            ForEach(SettingsTab.allCases) { tab in
                let chosen = viewModel.settingsTab == tab
                Button { viewModel.settingsTab = tab } label: {
                    HStack(spacing: 9) {
                        Image(systemName: tab.icon).font(.system(size: 12, weight: .semibold)).frame(width: 18)
                            .foregroundStyle(chosen ? Color.coral : Color.cream.opacity(0.65))
                        Text(tab.label).font(.system(size: 13, weight: chosen ? .semibold : .regular))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10).frame(height: 34)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.cream.opacity(chosen ? 0.14 : 0)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
            Spacer()
            Button { viewModel.startApplication() } label: {
                Label("Start", systemImage: "play.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(PillStyle(strong: true, tall: true))
            .keyboardShortcut(.defaultAction)
            .help("Close Settings and listen")
            Text("⌥Space brings you back here").font(.system(size: 10.5)).foregroundStyle(Color.cream.opacity(0.65))
                .frame(maxWidth: .infinity).padding(.top, 4)
        }
        .foregroundStyle(Color.cream)
        .padding(14).padding(.top, 34)
        .frame(width: 186)
        .background(Color.navy)
    }

    @ViewBuilder private var page: some View {
        switch viewModel.settingsTab {
        case .home: Page { HomePage(viewModel: viewModel, agent: agent) }
        case .voice: Page { VoicePage(viewModel: viewModel, agent: agent, live: agent.live) }
        case .control: Page { ControlPage(agent: agent) }
        case .tasks: WorkflowTab(store: viewModel.workflows, agent: agent)
        case .theme: Page { ThemePage(viewModel: viewModel) }
        case .environment:
            VStack(spacing: 0) {
                Page { EnvironmentPage(store: viewModel.environment, agent: agent) }
                EnvironmentSaveBar(store: viewModel.environment, agent: agent)
            }
        case .shortcuts: Page { ShortcutsPage(viewModel: viewModel) }
        }
    }
}

/// The workflow card, for when Settings is open and the panel isn't.
private struct WorkflowNotice: View {
    @ObservedObject var store: WorkflowStore
    var body: some View {
        if store.card != nil {
            WorkflowCard(store: store).frame(width: 360).background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.navy))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.cream.opacity(0.3)))
        }
    }
}

// MARK: - Pages

private struct HomePage: View {
    @ObservedObject var viewModel: AppModel
    @ObservedObject var agent: AgentStore
    @State private var seesScreen = CGPreflightScreenCaptureAccess()
    @State private var mayControl = AXIsProcessTrusted()

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Say it, and it's done.").font(.system(size: 20, weight: .bold, design: .rounded))
                Text("Try “Open Chrome and search for flights to Boston”.").font(.system(size: 12.5)).foregroundStyle(Color.cream.opacity(0.8))
                HStack(spacing: 8) {
                    Button { viewModel.talk() } label: { Label("Talk", systemImage: "mic.fill") }.buttonStyle(PillStyle(strong: true))
                    Button { viewModel.typeTask() } label: { Label("Type", systemImage: "keyboard") }.buttonStyle(PillStyle(onNavy: true))
                }
                .padding(.top, 6)
            }
            Spacer(minLength: 0)
            Bolt().frame(width: 56, height: 84).padding(.trailing, 14)
                .accessibilityHidden(true)
        }
        .foregroundStyle(Color.cream)
        .padding(20)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.navy))

        Card("Permissions") {
            permission("See windows", "Screen Recording", seesScreen, "Privacy_ScreenCapture")
            Line()
            permission("Click and type", "Accessibility", mayControl, "Privacy_Accessibility")
            Line()
            permission("Hear you", "Microphone", !viewModel.micDenied, "Privacy_Microphone")
        }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
            seesScreen = CGPreflightScreenCaptureAccess()
            mayControl = AXIsProcessTrusted()
        }

        Card("Project folder") {
            Row(agent.project?.lastPathComponent ?? "None chosen", note: "For coding tasks. It changes files only in this folder, and every task can be undone.") {
                HStack(spacing: 6) {
                    Button("New") { agent.newProject() }.buttonStyle(PillStyle()).help("Make a new empty folder")
                    Button("Choose…") { agent.chooseProject() }.buttonStyle(PillStyle())
                }
                .disabled(agent.isRunning)
            }
        }
    }

    private func permission(_ name: String, _ detail: String, _ ok: Bool, _ page: String) -> some View {
        Row(name, note: ok ? detail : "\(detail). Not in the list? Drag Autobots from the Finder window into it.") {
            if ok { Label("Allowed", systemImage: "checkmark.circle.fill").font(.system(size: 12, weight: .medium)) } else { PrivacyButton(page: page) }
        }
    }
}

private struct VoicePage: View {
    @ObservedObject var viewModel: AppModel
    @ObservedObject var agent: AgentStore
    @ObservedObject var live: LiveLink

    var body: some View {
        Card("Microphone") {
            Row(viewModel.micDenied ? "The microphone isn't allowed" : viewModel.isPlaying ? "Say something: the bar moves" : "Test your microphone") {
                if viewModel.micDenied { PrivacyButton(page: "Privacy_Microphone") } else {
                    Button(viewModel.isPlaying ? "Stop" : "Test") { viewModel.togglePlaying() }.buttonStyle(PillStyle())
                }
            }
            LevelMeter(monitor: viewModel.audioMonitor)
            Line()
            Switch("On when listening starts", note: "Off: you start muted.", isOn: $viewModel.micOnByDefault)
        }
        Card("Voice") {
            Switch("Live voice", note: "Fastest: it starts while you are still talking, and sees your screen. While the mic is on, your voice and whole screen go to OpenAI, except password apps. About $0.07 a minute plus the work. It rests after 10 quiet minutes and wakes when you talk. Off: it hears you too, and takes pictures only during tasks.", isOn: $agent.usesLive)
            if agent.usesLive, !live.problem.isEmpty { Text(live.problem).font(.system(size: 11.5, weight: .medium)) }
            Line()
            Switch("Speak replies", note: "Off: it just does the job. Needs Live voice.", isOn: $agent.speaksReplies).disabled(!agent.usesLive)
            Line()
            Switch("Start tasks from what I say", note: "Clear instructions start a task; other talk doesn't. Say “stop” to end one at once.", isOn: $agent.listensForTasks)
        }
    }
}

private struct ControlPage: View {
    @ObservedObject var agent: AgentStore

    var body: some View {
        Card("Your apps") {
            Switch("Use the browser and other apps", note: "All except password apps and Terminal. Pictures of the windows it uses go to the AI service. It never types passwords. Move the mouse or type to take over.", isOn: $agent.usesOtherApps)
            Line()
            Choice("Ask me", selection: $agent.asks, options: [("Never", .never), ("Serious steps", .serious), ("When unsure", .unsure)])
            Note(agent.asks == .never ? "Full access: it also pays, sends, submits and deletes without asking. A web page or email that tricks it could make it do that too."
                 : agent.asks == .serious ? "It just works, and asks only before paying, or before sending, submitting or deleting something you didn't ask for."
                 : "It asks before using a new app and before any step that could matter.", strong: agent.asks == .never)
            Line()
            Switch("Esc twice stops it", note: "In any app, while the agent is on.", isOn: $agent.escStops)
        }
        Card("Speed") {
            Choice("Cursor and typing", selection: $agent.glide, options: [("Slow", 0.8), ("Normal", 0.3), ("Fast", 0.1)])
            Line()
            Choice("Thinking", selection: $agent.fastest, options: [("Normal", false), ("Fastest", true)])
            Note("Fastest uses OpenAI's priority service, at about twice the price.")
        }
        Card("Your rules") {
            TextEditor(text: $agent.instructions).font(.system(size: 13)).scrollContentBackground(.hidden).padding(6).frame(height: 60)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.cream)).overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.navy.opacity(0.2)))
            Note("Always followed, for example “Use Safari”.")
        }
        Card("When to give up") {
            Dial("Turns per task", $agent.maxTurns, in: 10...150, by: 10)
            Dial("Tokens per task", $agent.maxThousandTokens, in: 100...4000, by: 100, unit: "thousand")
            Note("The AI service charges for tokens.")
        }
    }
}

private struct ThemePage: View {
    @ObservedObject var viewModel: AppModel

    var body: some View {
        Card("Privacy") {
            Switch("Hide from screen sharing", note: "The panel and the agent's cursor stay out of calls and recordings.", isOn: $viewModel.hidesFromSharing)
        }
        Card("Steps") {
            Switch("Show the scroll bar", isOn: $viewModel.showsScrollBar)
        }
    }
}

private struct ShortcutsPage: View {
    @ObservedObject var viewModel: AppModel

    var body: some View {
        Card("Always on") {
            keys("Stop, and back to Settings", "⌥Space")
            keys("Start listening / stop and close", "⌃⌥Space")
            keys("Stop the task", "⌃⌥X")
            keys("Let clicks through the panel", "⌃⌥T")
        }
        Card("More") {
            Switch("Use these too", isOn: $viewModel.usesShortcuts)
            if viewModel.usesShortcuts {
                Line()
                keys("Talk / stop listening", "⌃⌥L")
                keys("Mute", "⌃⌥M")
                keys("Allow / don't allow", "⌃⌥Y  ⌃⌥D")
                keys("Add this screen to the next task", "⌃⌥S")
                keys("Show the steps", "⌃⌥F")
                keys("Move the panel", "⌃⌥←  ⌃⌥→  ⌃⌥0")
                keys("Background", "⌃⌥-  ⌃⌥=")
            }
        }
        Card("Shared with other apps") {
            Switch("⌘D switches between talking and typing", note: "While the agent is on, other apps don't get it.", isOn: $viewModel.usesCommandD)
            Line()
            Switch("⌃Space starts and stops too", note: "macOS may use it to switch keyboards.", isOn: $viewModel.usesControlSpace)
        }
    }

    private func keys(_ title: String, _ shortcut: String) -> some View {
        Row(title) {
            Text(shortcut).font(.system(size: 12, weight: .semibold, design: .rounded)).padding(.horizontal, 9).frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.navy.opacity(0.1)))
        }
    }
}

/// Opens one page of System Settings › Privacy & Security.
struct PrivacyButton: View {
    let page: String
    var body: some View {
        Button("Allow…") {
            // Asking is what puts the app in macOS's list; opening the page alone doesn't.
            switch page {
            case "Privacy_Accessibility": AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            case "Privacy_ScreenCapture": CGRequestScreenCaptureAccess()
            default: break
            }
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(page)") { NSWorkspace.shared.open(url) }
            // macOS ignores the request for a while after a "Deny", so the app is shown ready to drag into the list.
            if page != "Privacy_Microphone" { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
        }
        .buttonStyle(PillStyle(strong: true))
    }
}

// MARK: - Building blocks
// Drawn here because macOS greys its own controls in a window that never takes the focus.

private struct Page<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 14, content: content).padding(.horizontal, 24).padding(.bottom, 24) }
    }
}

struct Card<Content: View>: View {
    let title: String
    let content: () -> Content
    init(_ title: String, @ViewBuilder content: @escaping () -> Content) { self.title = title; self.content = content }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(title).font(.system(size: 14, weight: .bold, design: .rounded))
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.navy.opacity(0.055)))
    }
}

struct Line: View {
    var body: some View { Rectangle().fill(Color.navy.opacity(0.1)).frame(height: 1) }
}

struct Note: View {
    let text: String
    var strong = false
    init(_ text: String, strong: Bool = false) { self.text = text; self.strong = strong }
    var body: some View {
        Text(text).font(.system(size: 11.5, weight: strong ? .semibold : .regular)).foregroundStyle(Color.navy.opacity(strong ? 1 : 0.7))
            .fixedSize(horizontal: false, vertical: true)
            .padding(strong ? 9 : 0).background(RoundedRectangle(cornerRadius: 9).fill(Color.coral.opacity(strong ? 0.35 : 0)))
    }
}

/// A name with an explanation, and its control on the right.
struct Row<Control: View>: View {
    let title: String
    let note: String
    let control: () -> Control
    init(_ title: String, note: String = "", @ViewBuilder control: @escaping () -> Control) { self.title = title; self.note = note; self.control = control }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium))
                if !note.isEmpty { Note(note) }
            }
            Spacer(minLength: 0)
            control()
        }
    }
}

struct Switch: View {
    let title: String
    var note = ""
    @Binding var isOn: Bool
    @Environment(\.isEnabled) private var isEnabled
    init(_ title: String, note: String = "", isOn: Binding<Bool>) { self.title = title; self.note = note; _isOn = isOn }

    var body: some View {
        Button { withAnimation(.easeOut(duration: 0.15)) { isOn.toggle() } } label: {
            Row(title, note: note) {
                Capsule().fill(isOn ? Color.coral : Color.navy.opacity(0.25)).frame(width: 40, height: 24)
                    .overlay(alignment: isOn ? .trailing : .leading) { Circle().fill(isOn ? Color.navy : Color.cream).padding(3) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityRepresentation { Toggle(title, isOn: $isOn) }
    }
}

/// One of a few, side by side.
private struct Choice<Value: Equatable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(String, Value)]
    init(_ title: String, selection: Binding<Value>, options: [(String, Value)]) { self.title = title; _selection = selection; self.options = options }

    var body: some View {
        Row(title) {
            HStack(spacing: 2) {
                ForEach(options.indices, id: \.self) { index in
                    let chosen = options[index].1 == selection
                    Button { selection = options[index].1 } label: {
                        Text(options[index].0).font(.system(size: 12, weight: chosen ? .semibold : .regular)).padding(.horizontal, 12).frame(height: 26)
                            .background(Capsule().fill(chosen ? Color.coral : .clear)).contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
            .padding(2).background(Capsule().fill(Color.navy.opacity(0.1)))
        }
    }
}

struct PillStyle: ButtonStyle {
    var strong = false
    var tall = false
    var onNavy = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: tall ? 14 : 12, weight: .semibold))
            .foregroundStyle(onNavy ? Color.cream : Color.navy)
            .padding(.horizontal, 14).frame(height: tall ? 38 : 28)
            .background(Capsule().fill(strong ? Color.coral : onNavy ? Color.cream.opacity(0.16) : Color.navy.opacity(0.12)))
            .opacity(!isEnabled ? 0.45 : configuration.isPressed ? 0.75 : 1)
            .contentShape(Capsule())
    }
}

private struct LevelMeter: View {
    @ObservedObject var monitor: AudioMonitor

    var body: some View {
        GeometryReader { geo in
            Capsule().fill(Color.navy.opacity(0.12)).overlay(alignment: .leading) {
                Capsule().fill(Color.coral).frame(width: min(geo.size.width, max(8, CGFloat(monitor.level) * geo.size.width * 10)))
            }
        }
        .frame(height: 8)
        .animation(.easeOut(duration: 0.1), value: monitor.level)
        .accessibilityHidden(true)
    }
}

/// A slider in Autobots' colours, moving in whole steps. VoiceOver gets a standard one.
private struct Dial: View {
    let name: String
    @Binding var amount: Int
    let steps: [Int]
    var unit = ""

    init(_ name: String, _ amount: Binding<Int>, in range: ClosedRange<Int>, by step: Int, unit: String = "") {
        self.name = name
        _amount = amount
        steps = Array(stride(from: range.lowerBound, through: range.upperBound, by: step))
        self.unit = unit
    }

    /// Position of the nearest step.
    private var index: Int { steps.lastIndex { $0 <= amount } ?? 0 }
    private var slot: Binding<Double> { Binding { Double(index) } set: { amount = steps[Int($0.rounded())] } }
    private let knob: CGFloat = 18

    var body: some View {
        HStack(spacing: 14) {
            Text(name).font(.system(size: 13, weight: .medium)).frame(width: 110, alignment: .leading)
            Color.clear.frame(height: 22).overlay { GeometryReader { track($0.size.width - knob) } }
            Text("\(amount) \(unit)").font(.system(size: 12)).monospacedDigit().lineLimit(1).frame(width: 100, alignment: .trailing)
        }
        .accessibilityRepresentation { Slider(value: slot, in: 0...Double(steps.count - 1), step: 1) { Text(name) } }
    }

    private func track(_ length: CGFloat) -> some View {
        let reach = length * CGFloat(index) / CGFloat(steps.count - 1)
        return ZStack(alignment: .leading) {
            Capsule().fill(Color.navy.opacity(0.16)).frame(height: 6)
            Capsule().fill(Color.coral).frame(width: reach + knob / 2, height: 6)
            Circle().fill(Color.navy).frame(width: knob).offset(x: reach)
        }
        .frame(height: 22)
        .contentShape(.rect)
        .gesture(DragGesture(minimumDistance: 0).onChanged {
            slot.wrappedValue = min(max(($0.location.x - knob / 2) / length, 0), 1) * Double(steps.count - 1)
        })
    }
}
