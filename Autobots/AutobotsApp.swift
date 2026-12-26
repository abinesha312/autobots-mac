import SwiftUI
import AppKit
import Combine

@main
struct AutobotsApp: App {
    @NSApplicationDelegateAdaptor private var main: Main

    var body: some Scene {
        MenuBarExtra { StatusMenu(model: main.model) } label: {
            Image(nsImage: Bolt.menuImage).accessibilityLabel("Autobots")
        }
    }
}

/// Puts the parts together: the panel, the menu bar icon, the Settings window and the backend.
final class Main: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model = AppModel()
    private var side: SideWindow?
    private var icon: AgentIcon?
    private lazy var settings = makeSettings()
    private var quitSignal: DispatchSourceSignal?
    /// The app you used before Settings, which comes back when it closes.
    private var before: NSRunningApplication?

    func applicationDidFinishLaunching(_: Notification) {
        quitWhenKilled()
        let side = SideWindow(viewModel: model)
        self.side = side
        icon = AgentIcon(viewModel: model)
        model.captureContext = { side.captureContextProvider }
        model.openSettings = { [unowned self] in showSettings() }
        model.closeSettings = { [unowned self] in if model.settingsOpen { settings.close() } }
        #if DEBUG
        SelfTest.runIfRequested(viewModel: model) { [unowned self] in showSettings() }
        #endif
        if !isSelfTest {
            // Nothing works without a key, so a fresh copy starts there.
            if !model.environment.canWork { model.settingsTab = .environment }
            showSettings()
        }
        LiveAnswerService.warmUp()
        Task { await startBackend() }
    }

    func applicationWillTerminate(_: Notification) { BackendProcess.stop() }

    /// Opening Autobots again from Applications or Spotlight brings Settings back.
    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        showSettings()
        return false
    }

    /// A killed app would leave its backend running, so the signal becomes a normal quit.
    private func quitWhenKilled() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        quitSignal = source
    }

    /// Waits for the backend without holding up the window, then lets the agent begin.
    @MainActor private func startBackend() async {
        let ready = await Task.detached(priority: .userInitiated) {
            BackendProcess.startIfNeeded()
            return BackendProcess.waitUntilReady(timeout: 40)
        }.value
        if !ready { model.show(notice: "AI answers are offline: the backend didn't start") }
        model.startLiveAnswers()
    }

    // MARK: Settings window

    /// A normal window with a Dock icon. While the agent works there is neither.
    private func makeSettings() -> NSWindow {
        let content = NSHostingView(rootView: SettingsView(viewModel: model, agent: model.agent))
        content.sizingOptions = [] // or the title bar is added to the height
        let window = SettingsWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 620),
                                    styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                    backing: .buffered, defer: false)
        window.title = "Autobots"
        (window.titleVisibility, window.titlebarAppearsTransparent) = (.hidden, true)
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 680, height: 460)
        window.collectionBehavior = .fullScreenNone // the green button fills the screen, and the menu bar stays
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = NSColor(.navy)
        window.contentView = content
        window.delegate = self
        window.center()
        if !isSelfTest { window.setFrameAutosaveName("Settings") }
        return window
    }

    private func showSettings() {
        model.settingsOpen = true
        settings.sharingType = model.hidesFromSharing ? .none : .readOnly
        if let front = NSWorkspace.shared.frontmostApplication, front != .current { before = front }
        NSApp.setActivationPolicy(.regular)
        settings.deminiaturize(nil)
        settings.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// ✕ quits the app. Start and the shortcuts close the window from code, which doesn't come through here.
    func windowShouldClose(_: NSWindow) -> Bool {
        NSApp.terminate(nil)
        return false
    }

    func windowWillClose(_: Notification) {
        model.settingsOpen = false
        let wasActive = NSApp.isActive
        NSApp.setActivationPolicy(.accessory)
        if wasActive { before?.activate() }
    }
}

/// The second icon in the menu bar. One click listens, the next stops; while the agent works, a click stops it.
final class AgentIcon: NSObject {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let viewModel: AppModel
    private var watch: AnyCancellable?

    init(viewModel: AppModel) {
        self.viewModel = viewModel
        super.init()
        item.button?.target = self
        item.button?.action = #selector(press)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        watch = Publishers.Merge3(viewModel.objectWillChange, viewModel.agent.objectWillChange, viewModel.agent.live.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.draw() }
        draw()
    }

    /// A click listens or stops; a right-click or Control-click opens Settings.
    @objc private func press() {
        let event = NSApp.currentEvent
        let opensSettings = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        opensSettings ? viewModel.openSettings?() : viewModel.pressIcon()
    }

    private func draw() {
        let agent = viewModel.agent
        let (symbol, color, help): (String, NSColor?, String) =
            agent.isWaitingForApproval ? ("hand.raised.fill", NSColor(.coral), "Autobots needs your OK")
            : agent.isRunning ? ("cursorarrow.rays", NSColor(.coral), "Working. Click to stop")
            : !viewModel.isPlaying ? ("cursorarrow", nil, "Click, then say what to do")
            : viewModel.micMuted ? ("mic.slash.fill", NSColor(.coral), "The mic is muted (⌃⌥M)")
            : ("mic.fill", NSColor(.coral), "Listening. Click to stop")
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)
        if let color {
            item.button?.image = image?.withSymbolConfiguration(.init(paletteColors: [color]))
        } else {
            image?.isTemplate = true // follows the menu bar's own colour
            item.button?.image = image
        }
        item.button?.toolTip = (viewModel.notice ?? (agent.live.problem.isEmpty ? help : agent.live.problem)) + "\nRight-click for Settings"
    }
}

/// The menu behind the bolt.
private struct StatusMenu: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Button(model.isPanelVisible && !model.settingsOpen ? "Stop and Close (⌃⌥Space)" : "Start (⌃⌥Space)", action: model.togglePanel)
        Button(model.isPlaying && !model.micMuted ? "Stop Listening (⌃⌥L)" : "Talk (⌃⌥L)", action: model.pressMic)
        Button("Settings… (⌥Space)") { model.openSettings?() }
        Divider()
        MoreMenu(viewModel: model)
    }
}
