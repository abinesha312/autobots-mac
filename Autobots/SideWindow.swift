import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

final class PanelPresentation: ObservableObject {
    @Published var isOpen = false
    @Published var layout: PanelLayout
    init(layout: PanelLayout) { self.layout = layout }
}

/// A window that opens without bringing this app to the front.
class QuietPanel: NSPanel {
    /// The editing command behind a shortcut. A menu bar app has no Edit menu to provide these.
    static func editAction(for event: NSEvent) -> Selector? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        return switch (flags, event.charactersIgnoringModifiers?.lowercased()) {
        case (.command, "v"): #selector(NSText.paste(_:))
        case (.command, "c"): #selector(NSText.copy(_:))
        case (.command, "x"): #selector(NSText.cut(_:))
        case (.command, "a"): #selector(NSText.selectAll(_:))
        case (.command, "z"): Selector(("undo:"))
        case ([.command, .shift], "z"): Selector(("redo:"))
        default: nil
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isKeyWindow, let action = Self.editAction(for: event), NSApp.sendAction(action, to: nil, from: self) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// Settings: a normal window, which goes behind the app you click.
final class SettingsWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, event.charactersIgnoringModifiers == "m" { miniaturize(nil); return true }
        if let action = QuietPanel.editAction(for: event), NSApp.sendAction(action, to: nil, from: self) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// Never takes focus, whatever is clicked: the app behind stays in front and keeps its own keyboard focus.
/// While a text box here is in use, keys are picked up on their way to that app and typed into the box.
final class SidePanel: QuietPanel {
    /// Called when typing here starts or stops.
    var onTyping: ((Bool) -> Void)?
    private(set) var isTyping = false
    private let keys = KeyCapture()
    private var clickMonitor: Any?
    private var appObserver: NSObjectProtocol?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    // macOS would otherwise push the window below the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// Starts typing into a text box. Returns false when macOS hasn't allowed it yet, and asks for that.
    /// Clicking anywhere else, or switching apps, stops it.
    @discardableResult
    func startTyping(in view: NSView) -> Bool {
        // The text box's own editor counts as the box.
        if !((firstResponder as? NSView)?.isDescendant(of: view) ?? false) { makeFirstResponder(view) }
        if isTyping { return true }
        guard keys.start({ [weak self] in self?.type($0) }) else {
            makeFirstResponder(nil)
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            return false
        }
        isTyping = true
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            self?.stopTyping()
        }
        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in self?.stopTyping() }
        onTyping?(true)
        return true
    }

    /// Lets the keys go to the app behind again.
    func stopTyping() {
        guard isTyping else { return }
        isTyping = false
        keys.stop()
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        if let appObserver { NSWorkspace.shared.notificationCenter.removeObserver(appObserver) }
        clickMonitor = nil
        appObserver = nil
        makeFirstResponder(nil)
        onTyping?(false)
    }

    /// Puts one key press into the text box in use.
    /// macOS only runs its usual key handling in the focused window, so editing keys are mapped here.
    func type(_ event: NSEvent) {
        guard let text = firstResponder as? NSTextView else { return }
        if let action = Self.editAction(for: event) {
            text.tryToPerform(action, with: nil)
            return
        }
        let shift = event.modifierFlags.contains(.shift), option = event.modifierFlags.contains(.option)
        let command: Selector? = switch Int(event.keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter: #selector(NSResponder.insertNewline(_:))
        case kVK_Escape: #selector(NSResponder.cancelOperation(_:))
        case kVK_Tab: #selector(NSResponder.insertTab(_:))
        case kVK_Delete: option ? #selector(NSResponder.deleteWordBackward(_:)) : #selector(NSResponder.deleteBackward(_:))
        case kVK_ForwardDelete: #selector(NSResponder.deleteForward(_:))
        case kVK_LeftArrow: shift ? #selector(NSResponder.moveLeftAndModifySelection(_:)) : #selector(NSResponder.moveLeft(_:))
        case kVK_RightArrow: shift ? #selector(NSResponder.moveRightAndModifySelection(_:)) : #selector(NSResponder.moveRight(_:))
        case kVK_UpArrow: #selector(NSResponder.moveUp(_:))
        case kVK_DownArrow: #selector(NSResponder.moveDown(_:))
        default: nil
        }
        if let command {
            text.doCommand(by: command)
        } else if let typed = event.characters, let first = typed.unicodeScalars.first,
                  first.value >= 0x20, !(0xF700...0xF8FF).contains(first.value) { // function keys have no text
            text.insertText(typed, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
    }

    // A click on anything but a text box ends typing.
    override func sendEvent(_ event: NSEvent) {
        if isTyping, event.type == .leftMouseDown {
            var view = contentView?.hitTest(event.locationInWindow)
            while let current = view, !(current is NSTextView), !((current as? NSTextField)?.isEditable ?? false) { view = current.superview }
            if view == nil { stopTyping() }
        }
        super.sendEvent(event)
    }

    override func orderOut(_ sender: Any?) {
        stopTyping()
        super.orderOut(sender)
    }
}

/// Takes key presses before the focused app gets them, so typing needs no focus. Only runs while a text box is in use.
/// Needs Accessibility permission. Nothing is stored.
private final class KeyCapture {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var onKey: ((NSEvent) -> Void)?

    deinit { stop() }

    /// Returns false when macOS refuses, which means the permission is missing.
    func start(_ onKey: @escaping (NSEvent) -> Void) -> Bool {
        stop()
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.keyUp.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let capture = Unmanaged<KeyCapture>.fromOpaque(context).takeUnretainedValue()
            return capture.handle(type, event) ? nil : Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        self.onKey = onKey
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        source = nil
        onKey = nil
    }

    /// True when the key is ours. Shortcuts such as ⌘Tab and this app's own ⌃⌥ keys go through as usual.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        guard let key = NSEvent(cgEvent: event) else { return false }
        let flags = key.modifierFlags
        if flags.contains(.control) || (flags.contains(.command) && QuietPanel.editAction(for: key) == nil) { return false }
        // Handled after this returns: macOS switches off a tap that takes too long.
        if type == .keyDown { DispatchQueue.main.async { [weak self] in self?.onKey?(key) } }
        return true
    }
}

private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class SideWindow {
    private let window: SidePanel
    private let viewModel: AppModel
    private let presentation: PanelPresentation
    private var cancellables: Set<AnyCancellable> = []
    private var hideWork: DispatchWorkItem?
    private var pointerTimer: Timer?
    /// Tests put the pointer where they need it.
    static var pointer: () -> NSPoint = { NSEvent.mouseLocation }

    var captureContextProvider: CaptureContext {
        CaptureContext(windowID: CGWindowID(UInt32(clamping: window.windowNumber)), screen: screen)
    }

    init(viewModel: AppModel) {
        self.viewModel = viewModel
        let layout = PanelLayout(area: Self.screen(at: viewModel.displayIndex).visibleFrame, place: viewModel.place,
                                 size: CGSize(width: viewModel.panelWidth, height: viewModel.panelHeight))
        presentation = PanelPresentation(layout: layout)

        window = SidePanel(contentRect: layout.frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.level = .statusBar // above full-screen apps too
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.appearance = NSAppearance(named: .darkAqua)

        let hosting = FirstClickHostingView(rootView: SideView(
            viewModel: viewModel, agent: viewModel.agent, audio: viewModel.audioMonitor, presentation: presentation, live: viewModel.agent.live, workflows: viewModel.workflows))
        hosting.sizingOptions = []
        window.contentView = hosting
        window.setFrame(layout.frame, display: false)
        window.onTyping = { [weak viewModel] in
            if $0 { viewModel?.isTyping = true } else { viewModel?.typingEnded() }
        }
        viewModel.endTyping = { [weak self] in self?.window.stopTyping() }
        // Asked for by ⌘D or the menu, so the text box is ready to type in.
        viewModel.$showsBar
            .removeDuplicates()
            .filter { $0 }
            .delay(for: .seconds(0.35), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.viewModel.showsBar, let box = Self.textBox(in: self.window.contentView) else { return }
                self.window.startTyping(in: box)
            }
            .store(in: &cancellables)

        Publishers.CombineLatest4(viewModel.$panelWidth, viewModel.$place, viewModel.$displayIndex, viewModel.$panelHeight)
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.reposition() }
            .store(in: &cancellables)

        viewModel.$clicksPassThrough
            .sink { [weak self] in self?.setPassThrough($0) }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.reposition() }
            .store(in: &cancellables)

        // The values are only in place once the change is over, hence the hop to the main queue.
        Publishers.Merge3(viewModel.objectWillChange, viewModel.agent.objectWillChange, viewModel.workflows.objectWillChange)
            .receive(on: DispatchQueue.main)
            .compactMap { [weak viewModel] in viewModel.map { [$0.isPanelVisible && !$0.settingsOpen && $0.needsPanel, $0.settingsOpen] } }
            .removeDuplicates()
            .sink { [weak self] in $0[0] ? self?.show() : self?.hide(atOnce: $0[1]) }
            .store(in: &cancellables)

        viewModel.$hidesFromSharing
            .sink { [weak self] hidden in
                self?.window.sharingType = hidden ? .none : .readOnly
            }
            .store(in: &cancellables)
    }

    private static func textBox(in view: NSView?) -> NSView? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { textBox(in: $0) }.first
    }

    /// Lets clicks through to the app behind, except on the bar, so its menu can turn it off again.
    /// A window that ignores the mouse isn't told where it is, so the position is checked while this is on.
    private func setPassThrough(_ on: Bool) {
        pointerTimer?.invalidate()
        pointerTimer = nil
        guard on else { return window.ignoresMouseEvents = false }
        window.stopTyping()
        followPointer()
        let timer = Timer(timeInterval: 0.03, repeats: true) { [weak self] _ in self?.followPointer() }
        RunLoop.main.add(timer, forMode: .common)
        pointerTimer = timer
    }

    /// Takes the mouse on the bar and lets go everywhere else.
    /// Nothing changes in the middle of a drag.
    private func followPointer() {
        guard NSEvent.pressedMouseButtons == 0 else { return }
        // A question from the agent, and the opacity slider, must stay clickable.
        let areas = [viewModel.agent.isWaitingForApproval || viewModel.showsOpacity || !viewModel.hasBar ? window.frame : presentation.layout.bar]
        let point = Self.pointer()
        let ignores = !areas.contains { $0.contains(point) }
        if window.ignoresMouseEvents != ignores { window.ignoresMouseEvents = ignores }
    }

    private static func screen(at index: Int) -> NSScreen {
        let screens = NSScreen.screens
        return screens.indices.contains(index) ? screens[index] : (NSScreen.main ?? screens[0])
    }

    private var screen: NSScreen { Self.screen(at: viewModel.displayIndex) }

    private func reposition() {
        guard !NSScreen.screens.isEmpty else { return }
        let layout = PanelLayout(area: screen.visibleFrame, place: viewModel.place,
                                 size: CGSize(width: viewModel.panelWidth, height: viewModel.panelHeight))
        presentation.layout = layout
        window.setFrame(layout.frame, display: true)
    }

    private func show() {
        hideWork?.cancel()
        reposition()
        window.orderFrontRegardless()
        // Let the closed shape draw once so the opening animates.
        DispatchQueue.main.async { [presentation] in presentation.isOpen = true }
    }

    /// Closes with its animation, or at once when Settings takes its place.
    private func hide(atOnce: Bool) {
        window.stopTyping()
        presentation.isOpen = false
        let work = DispatchWorkItem { [weak self] in self?.window.orderOut(nil) }
        hideWork?.cancel()
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (atOnce ? 0 : 0.45), execute: work)
    }
}
