import Foundation
import Combine
import SwiftUI
import AppKit
import Carbon.HIToolbox

/// What the interview modes know about the job.
struct JobDetails: Codable, Equatable, Savable {
    var company = ""
    var role = ""
    var description = ""
    var isEmpty: Bool { company.isEmpty && role.isEmpty && description.isEmpty }
}

final class AppModel: ObservableObject {

    // MARK: Settings
    @Saved("FontSize") var textSize = 15.0
    @Saved("BarWidth") var panelWidth: CGFloat = 340
    static let widthRange: ClosedRange<CGFloat> = 300...480
    @Saved("PlaceX") private var placeX = 0.5
    @Saved("PlaceY") private var placeY = 0.0
    /// Middle of the bar as a part of the screen: top centre at first.
    @Published var place = CGPoint(x: 0.5, y: 0) { didSet { (placeX, placeY) = (place.x, place.y) } }
    @Saved("SelectedScreenIndex") var displayIndex = 0
    @Saved("HideFromScreenRecording") var hidesFromSharing = false
    @Saved("ShowProgressBar") var showsScrollBar = false
    /// Panel background only; text stays solid.
    @Saved("PanelOpacity") var panelOpacity = 1.0
    static let opacityRange = 0.0...1.0
    @Saved("EnableGlobalKeyboardShortcuts") var usesShortcuts = true
    @Published var usesControlSpace = true { didSet { if !isSelfTest { UserDefaults.standard.set(!usesControlSpace, forKey: "NoControlSpace") } } }
    @Published var usesCommandD = true { didSet { if !isSelfTest { UserDefaults.standard.set(!usesCommandD, forKey: "NoCommandD") } } }
    /// The mic is on whenever listening starts.
    @Saved("MicOnByDefault") var micOnByDefault = true
    /// Shorter questions are shown but not answered.
    @Saved("MinimumQuestionWords") var minimumQuestionWords = 7
    /// Screen captures go to the AI as pictures, not just their text.
    @Saved("SendsScreenPictures") var sendsScreenPictures = false
    @Saved("DiagramStyle") var diagramStyle = AppModel.defaultDiagramStyle
    @Saved("JobDetails") var job = JobDetails()
    static let defaultDiagramStyle = "Generate a clean, text-only minimalist system design flowchart on a white engineering grid background, using simple dark-outlined rectangular process nodes and diamond decision gates connected by precise orthogonal arrows, featuring crisp, high-contrast typography that explicitly names the exact cloud services inside each component block with zero icons, logos, or decorative graphics."

    // MARK: Live state
    /// Listening. Off until Start is pressed.
    @Published var isPlaying = false
    /// Measured from what the panel shows.
    @Published var panelHeight = PanelLayout.barHeight
    /// The last answer that was closed.
    @Published var dismissedAnswer = 0
    @Published var isPanelVisible = false
    @Published var micDenied = false
    /// The panel steps aside while this is true, but keeps listening.
    @Published var settingsOpen = false
    /// Short message in the footer; clears itself.
    @Published private(set) var notice: String?
    @Published var showsOpacity = false
    @Published private(set) var micMuted = false
    /// The bar with the text box. Normally there is none: the menu bar icon is enough.
    @Published var showsBar = false
    var hasBar: Bool { showsBar || showsDetails || showsOpacity }
    /// The panel only appears when it has something for you.
    var needsPanel: Bool { hasBar || workflows.card != nil || agent.waitingTask != nil || agent.highlight != nil || !agent.attachments.isEmpty }
    /// The steps, under the bar.
    @Published var showsDetails = false
    /// Clicks below the top bar go to whatever is behind the panel.
    @Published var clicksPassThrough = false
    /// Keys go into a text box in the panel instead of the app behind.
    @Published var isTyping = false
    var batches: [UUID: [PendingCapture]] = [:]
    @Published var settingsTab = SettingsTab.home

    let audioMonitor = AudioMonitor()
    let agent = AgentStore()
    let workflows = WorkflowStore()
    let environment = EnvironmentStore()
    let conversation = Conversation()
    let prompts = PromptStore()
    let models = AIModelStore()
    var openSettings: (() -> Void)?
    var closeSettings: (() -> Void)?
    var endTyping: (() -> Void)?
    private var mutedForTyping = false, keepsBar = false
    var captureContext: (() -> CaptureContext?)?

    var systemAudio: SystemAudioCapture { liveService.systemAudio }

    private var cancellables: Set<AnyCancellable> = []
    private let hotKeys = GlobalHotKeys()
    private var noticeWork: DispatchWorkItem?
    let liveService = LiveAnswerService()
    private var livePipelineReady = false
    private var rawAnswer: (id: Int, text: String) = (0, "")

    init() {
        liveService.owner = self
        place = CGPoint(x: placeX, y: placeY)
        panelWidth = min(max(panelWidth, Self.widthRange.lowerBound), Self.widthRange.upperBound)
        usesControlSpace = !UserDefaults.standard.bool(forKey: "NoControlSpace")
        usesCommandD = !UserDefaults.standard.bool(forKey: "NoCommandD")

        micMuted = !micOnByDefault
        liveService.setMic(!micMuted)
        agent.owner = self
        workflows.owner = self
        conversation.onYouSaid = { [weak self] in self?.agent.heard(key: $0, text: $1) }
        conversation.onSpeech = { [weak self] in self?.agent.speech($0, key: $1, text: $2, ended: $3) }
        conversation.ask = { [weak self] in self?.liveService.answer($0) }
        conversation.autoAnswer = false
        Publishers.CombineLatest(prompts.$selectedID, prompts.$modes)
            .map { id, modes in (modes.first { $0.id == id } ?? modes.first)?.isPractice ?? false }
            .removeDuplicates()
            .sink { [weak self] in self?.conversation.practice = $0 }
            .store(in: &cancellables)

        $minimumQuestionWords
            .sink { [weak self] in self?.conversation.minimumWords = $0 }
            .store(in: &cancellables)

        $isPlaying
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] on in
                guard let self, self.livePipelineReady else { return }
                self.liveService.setEnabled(on)
                self.updateLive()
            }
            .store(in: &cancellables)

        // ⌘D means something else in other apps, so it is only taken while the panel is open.
        Publishers.CombineLatest($isPanelVisible, $usesCommandD)
            .map { $0 && $1 }
            .removeDuplicates()
            .sink { [weak self] on in
                guard let self else { return }
                if on { self.hotKeys.register(id: 5, key: kVK_ANSI_D, modifiers: cmdKey) { [weak self] in self?.switchVoiceAndText() } } else { self.hotKeys.unregister(id: 5) }
            }
            .store(in: &cancellables)

        $usesControlSpace
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self.map { $0.registerShortcuts($0.usesShortcuts) } }
            .store(in: &cancellables)

        $isPanelVisible
            .removeDuplicates()
            .sink { [weak self] in self?.agent.watchEsc($0) }
            .store(in: &cancellables)

        $hidesFromSharing
            .sink { [weak self] in self?.agent.setHidden($0) }
            .store(in: &cancellables)

        $usesShortcuts
            .removeDuplicates()
            .sink { [weak self] in self?.registerShortcuts($0) }
            .store(in: &cancellables)
    }

    // MARK: Controls

    /// The Start and Stop button.
    func togglePlaying() {
        isPlaying.toggle()
        if isPlaying { setMic(muted: !micOnByDefault); agent.showCursor(true) }
    }

    /// Live runs while the mic button is on.
    func updateLive() { agent.live.set(isPlaying && agent.usesLive) }

    /// Voice: closes Settings, ends typing and listens, whatever was going on before.
    func talk() {
        showPanel()
        mutedForTyping = false
        keepsBar = showsBar
        endTyping?()
        keepsBar = false
        if !isPlaying { togglePlaying() }
        setMic(muted: false)
        agent.live.wake()
        // The bar says that it listens, then makes room.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in if self?.isTyping == false { self?.showsBar = false } }
    }

    /// The text box. The mic is quiet while you type, and comes back after.
    func typeTask() {
        showPanel()
        if isPlaying, !micMuted { mutedForTyping = true; setMic(muted: true) }
        showsBar = true
    }

    /// ⌘D: from talking to typing and back.
    func switchVoiceAndText() { showsBar ? talk() : typeTask() }

    /// The mic button: talk, or stop listening when it already hears you.
    func pressMic() { isPlaying && !micMuted && !settingsOpen ? togglePlaying() : talk() }

    /// The text box was left: with Return, a click elsewhere, or for the voice.
    func typingEnded() {
        isTyping = false
        guard !keepsBar else { return }
        showsBar = false
        if mutedForTyping { mutedForTyping = false; setMic(muted: false) }
    }

    /// The menu bar icon: stops the work, or turns listening on and off.
    func pressIcon() {
        if agent.isRunning { stopEverything() } else if isPlaying, !settingsOpen { closePanel() } else { talk() }
    }

    func toggleMic() { setMic(muted: !micMuted) }

    private func setMic(muted: Bool) {
        guard muted != micMuted else { return }
        micMuted = muted
        liveService.setMic(!muted)
    }

    func stopAnswer() {
        guard let id = conversation.streamingAnswer else { return }
        liveService.cancelAnswer(id)
        diagramStopped(id)
        conversation.stopAnswer()
    }

    func diagramStopped(_ id: Int) {
        if case .drawing = conversation.messages.last(where: { $0.id == id })?.diagram { conversation.setDiagram(id, .failed) }
    }

    /// Brings the panel up, closing Settings: only one of the two is ever on screen.
    func showPanel() {
        closeSettings?()
        isPanelVisible = true
    }

    /// The Settings button: opens the panel in full and listens, even if it was
    /// hidden, collapsed or paused before.
    func startApplication() {
        showPanel()
        if !isPlaying { togglePlaying() }
    }

    /// The shortcut: opens the panel and listens, or stops and closes it.
    func togglePanel() {
        if settingsOpen || !isPanelVisible { startApplication() } else { closePanel() }
    }

    /// Stops everything, the mic too, and puts the panel away.
    func closePanel() {
        stopEverything()
        isPlaying = false
        showsDetails = false
        showsBar = false
        isPanelVisible = false
        agent.showCursor(false)
    }

    /// ⌥Space: leaves the agent, stopping its task and the mic, and brings Settings up.
    func backToSettings() {
        if !settingsOpen { closePanel() }
        openSettings?()
    }

    // MARK: Panel

    func open(settings tab: SettingsTab) {
        settingsTab = tab
        openSettings?()
    }

    func changeOpacity(by step: Double) {
        panelOpacity = min(max(((panelOpacity + step) * 100).rounded() / 100, Self.opacityRange.lowerBound), Self.opacityRange.upperBound)
        show(notice: "Background \(Int((panelOpacity * 100).rounded()))%")
    }

    /// All on ⌃⌥, so they don't clash with SnapEye Notch's when both apps are open.
    private func registerShortcuts(_ enabled: Bool) {
        // Always available: the ways back when the panel is hidden, lets clicks through, or a task must end.
        hotKeys.register(id: 1, key: kVK_Space, modifiers: controlKey | optionKey) { [weak self] in self?.togglePanel() }
        if usesControlSpace { hotKeys.register(id: 4, key: kVK_Space, modifiers: controlKey) { [weak self] in self?.togglePanel() } } else { hotKeys.unregister(id: 4) }
        hotKeys.register(id: 6, key: kVK_Space, modifiers: optionKey) { [weak self] in self?.backToSettings() }
        hotKeys.register(id: 2, key: kVK_ANSI_T, modifiers: controlKey | optionKey) { [weak self] in self?.clicksPassThrough.toggle() }
        hotKeys.register(id: 3, key: kVK_ANSI_X, modifiers: controlKey | optionKey) { [weak self] in self?.stopEverything() }
        let others: [(UInt32, Int, () -> Void)] = [
            (8, kVK_ANSI_Y, { [weak self] in self?.agent.answerLatest(true) }),
            (9, kVK_ANSI_D, { [weak self] in self?.agent.answerLatest(false) }),
            (10, kVK_ANSI_L, { [weak self] in self?.pressMic() }),
            (11, kVK_ANSI_M, { [weak self] in self?.toggleMic() }),
            (12, kVK_ANSI_S, { [weak self] in self?.agent.attachScreen() }),
            (18, kVK_ANSI_F, { [weak self] in self?.showsDetails.toggle() }),
            (19, kVK_LeftArrow, { [weak self] in self?.place = ScreenSide.left.place }),
            (20, kVK_RightArrow, { [weak self] in self?.place = ScreenSide.right.place }),
            (25, kVK_ANSI_0, { [weak self] in self?.place = ScreenSide.center.place }),
            (23, kVK_ANSI_Equal, { [weak self] in self?.changeOpacity(by: 0.05) }),
            (24, kVK_ANSI_Minus, { [weak self] in self?.changeOpacity(by: -0.05) })
        ]
        for (id, key, action) in others {
            if enabled {
                hotKeys.register(id: id, key: key, modifiers: controlKey | optionKey, action: action)
            } else {
                hotKeys.unregister(id: id)
            }
        }
    }

    /// Ends the running task, and an answer being written.
    func stopEverything() {
        workflows.stopAll()
        agent.stop()
        agent.clearDrawings()
        stopAnswer()
    }

    // MARK: Live answers

    func startLiveAnswers() {
        livePipelineReady = true
        agent.connect()
        liveService.setEnabled(isPlaying)
        updateLive()
    }

    /// Text of the last screen read, for the self-test.
    var capturedText: String { liveService.lastScreenText }

    func answerToken(_ id: Int, _ token: String, replace: Bool) {
        rawAnswer = (id, replace || rawAnswer.id != id ? token : rawAnswer.text + token)
        let shown = AnswerText(rawAnswer.text)
        if !shown.text.isEmpty { conversation.answerText(id, shown.text, spans: shown.spans, markdown: rawAnswer.text) }
    }

    func answerEnded(_ id: Int, error: String?) {
        conversation.answerEnded(id, error: error)
    }

    func show(notice message: String) {
        notice = message
        noticeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.notice = nil }
        noticeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }
}

/// Quick places for the panel, along the top of the screen.
enum ScreenSide: String, CaseIterable {
    case left, center, right
    var name: String { self == .left ? "Left" : self == .right ? "Right" : "Centre" }
    var icon: String { self == .left ? "rectangle.lefthalf.inset.filled.arrow.left" : self == .right ? "rectangle.righthalf.inset.filled.arrow.right" : "rectangle.topthird.inset.filled" }
    var place: CGPoint { CGPoint(x: self == .left ? 0 : self == .right ? 1 : 0.5, y: 0) }
}
