import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit

/// What needs your OK, and what is never done. No UI, so it can be tested by itself.
enum ScreenRules {
    /// Apps that could run commands, change this Mac's safety settings or show passwords.
    private static let closed = [
        "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.", "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty",
        "com.github.wez.wezterm", "co.zeit.hyper", "com.apple.scripteditor2", "com.apple.automator", "com.apple.shortcuts",
        "com.apple.systempreferences", "com.apple.keychainaccess", "com.apple.passwords", "com.1password", "com.agilebits.",
        "com.bitwarden", "com.lastpass", "com.dashlane", "org.keepassxc", "com.apple.securityagent", "com.apple.loginwindow",
        "app.autobots", "app.snapeye"
    ]
    static func isClosed(_ bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased() else { return true }
        return closed.contains { id.hasPrefix($0) }
    }

    /// In these, Return in the text only makes a new line. Elsewhere it may send.
    private static let editors: Set<String> = ["com.apple.textedit", "com.apple.notes", "com.apple.stickies", "com.apple.iwork.pages", "com.microsoft.word"]
    static func returnIsSafe(bundleID: String?, role: String, label: String = "", value: String = "") -> Bool {
        if role == kAXTextAreaRole, editors.contains(bundleID?.lowercased() ?? "") { return true }
        // Searching or opening an address. A very long one could carry data out, and a script isn't an address.
        guard [kAXTextFieldRole, kAXComboBoxRole, kAXTextAreaRole, "AXSearchField"].contains(role), value.count <= 300,
              !value.lowercased().trimmingCharacters(in: .whitespaces).hasPrefix("javascript:") else { return false }
        return role == "AXSearchField" || label.range(of: #"\b(search|address|url)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
            && label.range(of: #"\b(e-?mail|street|postal|shipping|billing|home|delivery)\b"#, options: [.regularExpression, .caseInsensitive]) == nil
    }

    /// True when your own words name this app: "open Chrome" is already a yes to Google Chrome.
    static func isNamed(_ app: String, in words: String) -> Bool {
        let makers: Set<String> = ["google", "microsoft", "apple", "adobe", "the", "app", "for", "mac", "desktop", "browser", "studio", "pro"]
        let said = Set(words.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        let parts = app.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let telling = parts.filter { !makers.contains($0) }
        return !parts.isEmpty && Set(telling.isEmpty ? parts : telling).isSubset(of: said)
    }

    enum Care { case none, unclear, ask }

    /// When the agent stops to ask you.
    enum Asks: String { case never, serious, unsure }

    private static let money = #"\b(pay|payment|buy|purchase|place (your )?order|order now|checkout|check out|donate|transfer|subscribe)\b"#
    private static let final = #"\b(send|submit|post|publish|tweet|delete|erase|empty (the )?(trash|bin)|unsubscribe|deactivate)\b"#
    private static func has(_ pattern: String, _ text: String) -> Bool { text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }

    /// Pays, sends to others or deletes for good. What you asked for in those words needs no second yes, except money.
    static func isSerious(label: String, near: String = "", request: String) -> Bool {
        let vague = label.trimmingCharacters(in: .whitespaces).isEmpty || has(#"^\W*(continue|proceed|confirm|finish|place|ok|okay|yes|agree|accept)\W*$"#, label)
        if has(money, label) || vague && has(#"\b(card number|cvv|pay now|payment method|order total|place your order)\b"#, near) { return true }
        guard let match = label.range(of: final, options: [.regularExpression, .caseInsensitive]) else { return false }
        return !request.lowercased().contains(label[match].lowercased().prefix(5))
    }

    /// Return in a message box sends it.
    static func returnSends(app: String, window: String, label: String, request: String) -> Bool {
        has(#"\b(message|messages|chat|reply|comment|compose|whatsapp|slack|teams|telegram|discord|messenger|instagram)\b"#, "\(app) \(window) \(label)")
            && !has(#"\b(send|reply|respond|message|text|tell|write to|post|comment|chat)\b"#, request)
    }

    /// Labels that only sometimes matter, such as "Continue" on a cookie notice or a tool without a name.
    private static let unclear = try! NSRegularExpression(pattern: #"^(continue|ok|okay|apply|finish|proceed|place|got it|clear|update)$"#, options: .caseInsensitive)

    /// Who decides about a press: nobody, the careful check, or you.
    static func care(label: String, role: String) -> Care {
        guard needsOK(label: label, role: role) else { return .none }
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty || unclear.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)) != nil ? .unclear : .ask
    }

    /// Single letters and simple shortcuts choose tools in design apps; anything that may send, close or delete is yours to decide.
    static func care(_ key: Key) -> Care {
        if isHarmless(key) { return .none }
        let code = Int(key.code)
        if [kVK_Return, kVK_Delete, kVK_ForwardDelete, kVK_ANSI_Q, kVK_ANSI_W].contains(code), !(key.flags.isEmpty && [kVK_ANSI_Q, kVK_ANSI_W].contains(code)) { return .ask }
        return .unclear
    }

    private static let risky = try! NSRegularExpression(pattern: #"\b(send|submit|buy|purchase|order|pay|checkout|check out|book|reserve|subscribe|unsubscribe|donate|transfer|delete|remove|erase|trash|discard|don.?t save|clear|reset|empty|post|publish|tweet|reply|share|comment|invite|confirm|accept|agree|authori[sz]e|allow|grant|approve|sign|log ?out|sign ?out|log ?in|sign ?in|sign ?up|register|install|uninstall|update|upgrade|download|merge|deploy|push|apply|continue|proceed|yes|ok|finish|place|replace|overwrite|quit|restart|shut ?down|upload|call|dial|save changes)\b"#, options: .caseInsensitive)

    /// True when pressing something with this label could send, spend, delete or commit to something.
    /// A label that says nothing counts too.
    static func needsOK(label: String, role: String) -> Bool {
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only puts the cursor there.
        if [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField"].contains(role) { return false }
        if label.isEmpty { return true }
        return risky.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)) != nil
    }

    struct Key: Equatable {
        var code: CGKeyCode
        var flags: CGEventFlags = []
        var name: String
        static func == (a: Key, b: Key) -> Bool { a.code == b.code && a.flags == b.flags }
    }

    private static let codes: [String: Int] = [
        "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "escape": kVK_Escape, "esc": kVK_Escape, "space": kVK_Space,
        "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete, "up": kVK_UpArrow, "down": kVK_DownArrow,
        "left": kVK_LeftArrow, "right": kVK_RightArrow, "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G,
        "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N,
        "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U,
        "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y, "z": kVK_ANSI_Z, "0": kVK_ANSI_0, "1": kVK_ANSI_1,
        "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8,
        "9": kVK_ANSI_9, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash, "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal
    ]

    /// Reads "cmd+shift+s". Nil for anything unknown.
    static func key(_ text: String) -> Key? {
        var parts = text.lowercased().replacingOccurrences(of: " ", with: "").split(separator: "+").map(String.init)
        guard let last = parts.popLast(), let code = codes[last] else { return nil }
        var flags: CGEventFlags = []
        for part in parts {
            switch part {
            case "cmd", "command", "⌘": flags.insert(.maskCommand)
            case "shift", "⇧": flags.insert(.maskShift)
            case "alt", "option", "opt", "⌥": flags.insert(.maskAlternate)
            case "ctrl", "control", "⌃": flags.insert(.maskControl)
            default: return nil
            }
        }
        return Key(code: CGKeyCode(code), flags: flags, name: text)
    }

    /// Keys that only move, select, copy, undo, save or find.
    static func isHarmless(_ key: Key) -> Bool {
        let code = Int(key.code)
        if [kVK_Tab, kVK_Escape, kVK_UpArrow, kVK_DownArrow, kVK_LeftArrow, kVK_RightArrow, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown].contains(code) {
            return !key.flags.contains(.maskControl)
        }
        if [kVK_Delete, kVK_ForwardDelete].contains(code) { return !key.flags.contains(.maskCommand) }
        if key.flags == .maskCommand { return [kVK_ANSI_A, kVK_ANSI_C, kVK_ANSI_Z, kVK_ANSI_S, kVK_ANSI_F, kVK_ANSI_N, kVK_ANSI_T, kVK_ANSI_L].contains(code) }
        return false
    }
}

/// Turns a text into single key presses with a person's rhythm. Nothing is ever pasted.
enum Typist {
    enum Press: Equatable { case character(Character), key(String) }

    /// Code editors indent and close brackets by themselves, which would double what is typed.
    static func isCode(_ text: String) -> Bool {
        let lines = text.split(whereSeparator: \.isNewline)
        return lines.count > 1 && lines.contains { $0.first?.isWhitespace == true || "{}();:".contains($0.last ?? " ") }
    }

    /// The presses for a text. `alone` means nothing else is in the box, so what the editor adds can be removed.
    static func presses(_ text: String, alone: Bool) -> [Press] {
        let code = isCode(text)
        let tidy: [Press] = code && alone ? [.key("cmd+shift+right"), .key("forwarddelete")] : []
        var all: [Press] = [], last: Character = "\n"
        for character in text {
            if character.isNewline {
                // A space and a delete close a list of suggestions, which Return would accept.
                if code, last.isLetter || last.isNumber || last == "_" || last == "." { all += [.character(" "), .key("delete")] }
                all += tidy + [.key("return")]
                // Selects the editor's own indentation, so that the text's replaces it.
                if code { all.append(.key("cmd+shift+left")) }
                if code, alone { all.append(.key("forwarddelete")) }
            } else {
                all.append(.character(character))
            }
            last = character
        }
        return all + tidy
    }

    /// Milliseconds before the next press: uneven, with a short stop after a sentence or a line.
    static func pause(after press: Press, speed: Double) -> Int {
        let usual = speed > 0.5 ? 130.0 : speed > 0.2 ? 70 : 25
        let share: Double = switch press {
        case .key("return"): 3
        case .key: 0.3
        case .character(let character): ".,;:!?".contains(character) ? 2.2 : character == " " ? 0.8 : 1
        }
        return max(12, Int(usual * share * .random(in: 0.6...1.4)))
    }
}

/// Sees and uses other apps for the agent, with a cursor of its own. Everything that matters is
/// asked first. When you move the mouse or type, it waits until you pause.
@MainActor
final class ComputerControl {
    struct Outcome {
        var ok: Bool
        var text: String
        var image: Data?
        static func no(_ text: String) -> Outcome { Outcome(ok: false, text: text) }
    }

    /// Something in a window that can be read or used.
    private struct Element {
        var ax: AXUIElement
        var role: String
        var label: String
        var value: String
        var frame: CGRect
        var isSecure: Bool
    }

    /// What the agent saw last. Actions only count for the newest one.
    private struct View {
        var number: Int
        var app: NSRunningApplication
        var window: AXUIElement
        var frame: CGRect
        var elements: [Element]
        var picture: CGImage
    }

    private let ask: (String, String) async -> Bool
    private let overlay: ScreenOverlay
    /// Seconds the cursor takes to get somewhere.
    private let speed: () -> Double
    private let paused: (Bool) -> Void
    /// The careful check: true only for something plainly harmless.
    private let review: (String) async -> Bool
    private let captions: (Bool, String, String) -> Void
    /// You are still talking: open and look only, and never ask.
    var isDraft = false
    private var allowed: Set<pid_t> = []
    /// What you asked for, in your own words.
    var request = ""
    private var view: View?
    private var count = 0
    private var monitor: Any?
    /// When you last used the mouse or keyboard yourself.
    private var lastUser = Date.distantPast
    /// Everything in the box was just selected, so typing replaces it.
    private var selectedAll = false
    private let asks: () -> ScreenRules.Asks
    /// Your last click or key press. Moving the mouse doesn't disturb typing.
    private var lastTouch = Date.distantPast
    private var pointer = NSEvent.mouseLocation
    /// Marks our own events, so they aren't mistaken for yours.
    nonisolated private static let mark: Int64 = 0x4155544F
    private static let source: CGEventSource? = CGEventSource(stateID: .privateState)

    nonisolated init(overlay: ScreenOverlay, ask: @escaping (String, String) async -> Bool, review: @escaping (String) async -> Bool,
                     captions: @escaping (Bool, String, String) -> Void, speed: @escaping () -> Double, paused: @escaping (Bool) -> Void, asks: @escaping () -> ScreenRules.Asks) {
        self.asks = asks
        self.overlay = overlay
        self.ask = ask
        self.speed = speed
        self.review = review
        self.captions = captions
        self.paused = paused
    }

    /// A new request. The app you have in front may be used: that is what you are talking about.
    func begin(_ text: String, front: NSRunningApplication?, draft: Bool) {
        request = text
        isDraft = draft
        if let front, front.processIdentifier != getpid(), !ScreenRules.isClosed(front.bundleIdentifier) { allowed.insert(front.processIdentifier) }
    }

    nonisolated static func isOurs(_ event: NSEvent) -> Bool { event.cgEvent?.getIntegerValueField(.eventSourceUserData) == mark }

    nonisolated func taskEnded() {
        Task { @MainActor in
            allowed = []
            view = nil
            request = ""
            isDraft = false
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }

    // MARK: Actions

    func perform(_ name: String, _ args: [String: Any]) async -> Outcome {
        guard AXIsProcessTrusted() else {
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            return .no("Not possible yet: the user must allow Autobots under System Settings › Privacy & Security › Accessibility.")
        }
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            return .no("Not possible yet: the user must allow Autobots under System Settings › Privacy & Security › Screen & System Audio Recording, then reopen it.")
        }
        watchUser()
        guard await userPaused() else { return .no("Stopped") }
        let number = { (key: String) in (args[key] as? NSNumber)?.doubleValue }
        switch name {
        case "look": return await look(args["app"] as? String ?? "")
        case "open_app": return await open(app: args["app"] as? String ?? "")
        case "open_url": return await open(url: args["url"] as? String ?? "")
        case "captions":
            captions(args["on"] as? Bool ?? false, args["language"] as? String ?? "", args["who"] as? String ?? "mac")
            return Outcome(ok: true, text: "Done. The user sees it.")
        case "click", "type_text", "press_key", "scroll", "draw", "drag":
            guard let view, number("view").map(Int.init) == view.number else { return .no("That view is out of date. Look again first.") }
            guard !view.app.isTerminated else { return .no("\(self.name(view.app)) isn't running any more.") }
            let element: Element? = number("item").map(Int.init).flatMap { view.elements.indices.contains($0 - 1) ? view.elements[$0 - 1] : nil }
            if args["item"] != nil, element == nil { return .no("There is no such item in that view.") }
            if name == "draw" { return draw(args["marks"] as? [[String: Any]] ?? [], view) }
            overlay.draw([]) // drawings are about the old view
            switch name {
            case "click": return await click(view, element, x: number("x"), y: number("y"), twice: args["double"] as? Bool ?? false, why: args["why"] as? String ?? "", right: args["right"] as? Bool ?? false)
            case "drag": return await drag(view, from: (number("x"), number("y")), to: (number("to_x"), number("to_y")), why: args["why"] as? String ?? "")
            case "type_text": return await type((args["text"] as? String ?? "") + (args["enter"] as? Bool == true ? "\n" : ""), view, element, replace: args["replace"] as? Bool ?? false)
            case "press_key": return await press(args["key"] as? String ?? "", view, why: args["why"] as? String ?? "")
            default: return await scroll(view, up: args["direction"] as? String == "up", pages: number("pages") ?? 1)
            }
        default: return .no("Unknown action \(name)")
        }
    }

    private func name(_ app: NSRunningApplication) -> String { app.localizedName ?? "the app" }

    /// Asks once per app and task.
    private func mayUse(_ app: NSRunningApplication) async -> String? {
        if ScreenRules.isClosed(app.bundleIdentifier) { return "\(name(app)) can't be used by Autobots. Find another way, or ask the user to do it." }
        if allowed.contains(app.processIdentifier) { return nil }
        guard await permitted(name(app), "Use \(name(app))?", "Autobots wants to look at \(name(app)), click and type in it for this task.") else { return "The user said no to using \(name(app))." }
        allowed.insert(app.processIdentifier)
        return nil
    }

    private func look(_ wanted: String) async -> Outcome {
        guard let app = running(wanted) else { return .no(wanted.isEmpty ? "No app is in front." : "\(wanted) isn't open. Use open_app first.") }
        if let refusal = await mayUse(app) { return .no(refusal) }
        await bringForward(app)
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 1)
        // Browsers and Electron apps only describe their pages when asked.
        AXUIElementSetAttributeValue(ax, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(ax, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        try? await Task.sleep(for: .milliseconds(allowed.contains(app.processIdentifier) && view?.app == app ? 60 : 350))
        guard let window = Self.window(of: ax), let frame = Self.frame(window) else { return .no("\(name(app)) has no open window.") }
        await follow(frame)
        guard let picture = await Self.picture(app, frame) else { return .no("The window couldn't be captured. Try again.") }
        let elements = await Task.detached { Self.elements(in: window, app: ax, frame: frame) }.value
        guard !Task.isCancelled else { return .no("Stopped") }
        count += 1
        view = View(number: count, app: app, window: window, frame: frame, elements: elements, picture: picture)
        let scale = CGFloat(picture.width) / frame.width
        let lines = elements.enumerated().map { index, item -> String in
            let x = Int((item.frame.midX - frame.minX) * scale), y = Int((item.frame.midY - frame.minY) * scale)
            let value = item.isSecure ? " (password box, never typed into)" : item.value.isEmpty || item.value == item.label ? "" : " = \"\(item.value.prefix(300))\""
            return "[\(index + 1)] \(item.role.replacingOccurrences(of: "AX", with: "")) \"\(item.label.prefix(160))\"\(value) at \(x),\(y)"
        }
        let title = Self.string(window, kAXTitleAttribute)
        let text = "View \(count): \(name(app)), window \"\(title)\", picture \(picture.width)×\(picture.height).\n" + (lines.isEmpty ? "(nothing listed; use positions in the picture)" : lines.joined(separator: "\n"))
        return Outcome(ok: true, text: String(text.prefix(14_000)), image: ScreenFeed.jpeg(picture, quality: 0.75))
    }

    private func open(app wanted: String) async -> Outcome {
        guard !wanted.isEmpty else { return .no("Which app?") }
        if let app = running(wanted) {
            if let refusal = await mayUse(app) { return .no(refusal) }
            // The Dock also brings back an app that has no window open.
            if !app.isActive || Self.window(of: AXUIElementCreateApplication(app.processIdentifier)) == nil { _ = await clickDock(app.bundleURL) }
            await bringForward(app)
            await windowReady(app)
            return await seen("\(name(app)) is in front.", app)
        }
        guard let url = Self.installed(wanted) else { return .no("There is no app called \(wanted).") }
        if ScreenRules.isClosed(Bundle(url: url)?.bundleIdentifier) { return .no("\(wanted) can't be used by Autobots.") }
        guard await permitted(wanted, "Open \(wanted)?", "Autobots wants to open \(wanted), look at it, click and type in it for this task.") else { return .no("The user said no to opening \(wanted).") }
        var opened: NSRunningApplication?
        if await clickDock(url) {
            for _ in 0..<60 where opened == nil && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                opened = NSWorkspace.shared.runningApplications.first { $0.bundleURL?.standardizedFileURL == url.standardizedFileURL }
            }
        }
        if opened == nil { opened = try? await NSWorkspace.shared.openApplication(at: url, configuration: .init()) }
        guard !Task.isCancelled else { return .no("Stopped") }
        guard let app = opened else { return .no("\(wanted) didn't open.") }
        allowed.insert(app.processIdentifier)
        await windowReady(app)
        return await seen("\(name(app)) is open.", app)
    }

    /// Goes to the app's icon in the Dock and clicks it. False when it isn't there or the Dock is hidden.
    private func clickDock(_ url: URL?) async -> Bool {
        guard let url, let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return false }
        let lists = Self.value(AXUIElementCreateApplication(dock.processIdentifier), kAXChildrenAttribute) as? [AXUIElement] ?? []
        for item in lists.flatMap({ Self.value($0, kAXChildrenAttribute) as? [AXUIElement] ?? [] }) {
            guard let place = Self.value(item, kAXURLAttribute) as? URL, place.standardizedFileURL == url.standardizedFileURL, let frame = Self.frame(item) else { continue }
            let point = CGPoint(x: frame.midX, y: frame.midY)
            guard isShown(point), await userPaused(), await moveCursor(to: point) else { return false }
            overlay.ring(at: point)
            return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
        }
        return false
    }

    /// Waits until an app that is starting shows a window.
    private func windowReady(_ app: NSRunningApplication) async {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        for _ in 0..<60 where Self.window(of: ax) == nil && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .milliseconds(200))
    }

    private func open(url text: String) async -> Outcome {
        guard let url = URL(string: text), ["http", "https", "file"].contains(url.scheme?.lowercased() ?? ""),
              let browser = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!) else { return .no("That address can't be opened.") }
        let title = FileManager.default.displayName(atPath: browser.path)
        let bundleID = Bundle(url: browser)?.bundleIdentifier
        let open = NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == bundleID }
        // A long address can carry data out, so it is always shown first.
        if !ScreenRules.isNamed(title, in: request) && open.map({ !allowed.contains($0.processIdentifier) }) ?? true || text.count > 300 {
            guard await confirm("Open this in \(title)?", text, serious: text.count > 300) else { return .no("The user said no to opening it.") }
        }
        if open?.isActive != true { _ = await clickDock(browser) }
        guard !Task.isCancelled else { return .no("Stopped") }
        guard let app = try? await NSWorkspace.shared.open([url], withApplicationAt: browser, configuration: .init()) else { return .no("It didn't open.") }
        allowed.insert(app.processIdentifier)
        try? await Task.sleep(for: .seconds(2))
        return await seen("Opened in \(name(app)).", app)
    }

    private func click(_ view: View, _ element: Element?, x: Double?, y: Double?, twice: Bool, why: String, onlyClick: Bool = false, right: Bool = false) async -> Outcome {
        let scale = CGFloat(view.picture.width) / view.frame.width
        guard let point = element.map({ CGPoint(x: $0.frame.midX, y: $0.frame.midY) })
            ?? x.flatMap({ x in y.map { CGPoint(x: view.frame.minX + x / scale, y: view.frame.minY + $0 / scale) } }) else { return .no("Say which item, or give x and y.") }
        guard element != nil || view.frame.contains(point) else { return .no("That position is outside the window.") }
        if let problem = await changed(view, element, at: point) { return .no(problem) }

        let under = element ?? Self.element(at: point, app: view.app)
        if under?.isSecure == true { return .no("That is a password box. Ask the user to fill it in.") }
        let label = [under?.label, under?.value].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        // A right-click only opens a menu.
        let care = right ? .none : ScreenRules.care(label: label, role: under?.role ?? "")
        let shown = label.isEmpty ? "something without a name" : "“\(label.prefix(80))”"
        var passes = care == .none
        let near = care == .none ? "" : view.elements.filter { !$0.isSecure && abs($0.frame.midY - point.y) < 160 }.prefix(14).map { $0.label.isEmpty ? $0.value : $0.label }.filter { !$0.isEmpty }.joined(separator: " | ")
        if care == .unclear, asks() == .unsure {
            passes = await review("Click \(shown) in \(name(view.app)), window “\(Self.string(view.window, kAXTitleAttribute))”. Its reason: \(why). Around it: \(near.prefix(700))")
        }
        if !passes {
            guard await confirm("Click \(shown) in \(name(view.app))?", why, serious: ScreenRules.isSerious(label: label, near: near, request: request)) else { return .no("The user said no to that click.") }
            if let problem = await changed(view, element, at: point) { return .no(problem) } // time has passed
        }
        guard await userPaused() else { return .no("Stopped") }
        selectedAll = false
        // The spot can't be reached with the cursor when it is covered or scrolled away.
        await bringForward(view.app)
        let isText = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField"].contains(under?.role ?? "")
        guard view.frame.contains(point) || element?.role == kAXMenuItemRole, owner(at: point) == view.app.processIdentifier else {
            guard let element, !twice, !right else { return .no("Another window covers that spot. Look again.") }
            // Pressed without a real click, but the cursor still goes there, so you see what happens.
            if isShown(point) {
                guard await moveCursor(to: point) else { return .no("Stopped") }
                if let problem = await changed(view, element, at: point) { return .no(problem) }
                overlay.ring(at: point)
            }
            guard !Task.isCancelled, await pressed(element, isText: isText, view.app) else { return .no("Another window covers that spot. Look again.") }
            return onlyClick ? Outcome(ok: true, text: "") : await settled("Pressed.", view.app)
        }
        guard await moveCursor(to: point) else { return .no("Stopped") }
        // You, or the app, may have moved something while the cursor was on its way.
        if let problem = await changed(view, element, at: point) { return .no(problem) }
        guard !Task.isCancelled, owner(at: point) == view.app.processIdentifier else { return .no("The screen changed. Look again.") }
        overlay.ring(at: point)
        if let element, !twice, !right, await pressed(element, isText: isText, view.app) {
            return onlyClick ? Outcome(ok: true, text: "") : await settled("Clicked.", view.app)
        }
        // Some things only take a real click. Your pointer goes back to where you had it.
        let own = CGEvent(source: nil)?.location
        defer { giveBack(own) }
        for press in 1...(twice ? 2 : 1) {
            for kind in right ? [CGEventType.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp] {
                let event = CGEvent(mouseEventSource: Self.source, mouseType: kind, mouseCursorPosition: point, mouseButton: right ? .right : .left)
                event?.setIntegerValueField(.mouseEventClickState, value: Int64(press))
                post(event)
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
        return onlyClick ? Outcome(ok: true, text: "") : await settled("Clicked.", view.app)
    }

    /// Clicks without touching your pointer, where the app allows that. False means a real click is needed.
    private func pressed(_ element: Element, isText: Bool, _ app: NSRunningApplication) async -> Bool {
        if isText {
            guard AXUIElementSetAttributeValue(element.ax, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else { return false }
            try? await Task.sleep(for: .milliseconds(80))
            var focus: CFTypeRef?
            AXUIElementCopyAttributeValue(element.ax, kAXFocusedAttribute as CFString, &focus)
            return focus as? Bool == true
        }
        // "Couldn't complete" also comes back when the press opened something, so it isn't repeated.
        return [.success, .cannotComplete].contains(AXUIElementPerformAction(element.ax, kAXPressAction as CFString))
    }

    /// Puts your pointer back after a real click, drag or scroll.
    private func giveBack(_ place: CGPoint?) {
        guard let place else { return }
        CGWarpMouseCursorPosition(place)
        pointer = NSEvent.mouseLocation
    }

    /// Presses at one place, moves and lets go at another. Both ends must belong to the app that was seen.
    private func drag(_ view: View, from: (Double?, Double?), to: (Double?, Double?), why: String) async -> Outcome {
        let scale = CGFloat(view.picture.width) / view.frame.width
        guard let x = from.0, let y = from.1, let toX = to.0, let toY = to.1 else { return .no("Give the start and the end of the drag.") }
        let start = CGPoint(x: view.frame.minX + x / scale, y: view.frame.minY + y / scale)
        let end = CGPoint(x: view.frame.minX + toX / scale, y: view.frame.minY + toY / scale)
        guard view.frame.contains(start), view.frame.contains(end) else { return .no("Both places must be inside the window.") }
        if let problem = await changed(view, nil, at: start) { return .no(problem) }
        let what = Self.element(at: start, app: view.app), target = Self.element(at: end, app: view.app)
        func shown(_ item: Element?) -> String { item.map { $0.label.isEmpty ? $0.value : $0.label }.flatMap { $0.isEmpty ? nil : "“\($0.prefix(60))”" } ?? "an unnamed place" }
        let action = "Drag \(shown(what)) to \(shown(target)) in \(name(view.app))"
        let trashes = (target?.label ?? "").range(of: #"\b(trash|bin)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
        if asks() == .serious ? trashes : asks() == .unsure ? !(await review("\(action). Its reason: \(why)")) : false {
            guard await ask(action + "?", why) else { return .no("The user said no to that.") }
        }
        guard await userPaused() else { return .no("Stopped") }
        await bringForward(view.app)
        if let problem = await changed(view, nil, at: start) { return .no(problem) }
        guard owner(at: start) == view.app.processIdentifier, owner(at: end) == view.app.processIdentifier else { return .no("Another window covers one of the places. Look again.") }
        guard await moveCursor(to: start), !Task.isCancelled else { return .no("Stopped") }
        let began = Date(), own = CGEvent(source: nil)?.location
        defer { giveBack(own) }
        func send(_ kind: CGEventType, _ place: CGPoint) { post(CGEvent(mouseEventSource: Self.source, mouseType: kind, mouseCursorPosition: place, mouseButton: .left)) }
        send(.leftMouseDown, start)
        try? await Task.sleep(for: .milliseconds(120))
        let steps = max(12, Int(speed() * 120))
        var place = start, stopped = false
        for step in 1...steps {
            if Task.isCancelled || lastUser > began { stopped = true; break }
            let t = Double(step) / Double(steps)
            place = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            send(.leftMouseDragged, place)
            await overlay.move(to: place, seconds: 0)
            try? await Task.sleep(for: .milliseconds(10))
        }
        // Always let go, and where it began if it was interrupted.
        if stopped { send(.leftMouseDragged, start); place = start } else { try? await Task.sleep(for: .milliseconds(120)) }
        send(.leftMouseUp, place)
        return stopped ? .no("The user took over during the drag, so it was let go. Look again.") : await settled("Dragged.", view.app)
    }

    private func isShown(_ point: CGPoint) -> Bool {
        NSScreen.screens.contains { $0.frame.contains(NSPoint(x: point.x, y: ScreenOverlay.height - point.y)) }
    }

    /// Takes the cursor to what is being used, unless it is there already.
    private func follow(_ area: CGRect?) async {
        guard let area, area.width > 0, !area.contains(overlay.cursor ?? .init(x: -1, y: -1)) else { return }
        let point = CGPoint(x: area.midX, y: area.midY)
        if isShown(point) { _ = await moveCursor(to: point) }
    }

    /// Moves the agent's cursor to a place; yours stays where it is. If you use the mouse or
    /// keyboard meanwhile, it waits for you. False when the task was stopped.
    private func moveCursor(to point: CGPoint) async -> Bool {
        while !Task.isCancelled {
            let from = overlay.cursor ?? CGEvent(source: nil)?.location ?? point, began = Date()
            let far = hypot(point.x - from.x, point.y - from.y)
            await overlay.move(to: point, seconds: max(0.25, speed() * min(max(far / 350, 1), 2.5)))
            if lastUser < began { return !Task.isCancelled }
            guard await userPaused() else { return false }
        }
        return false
    }

    private func type(_ text: String, _ view: View, _ element: Element?, replace: Bool) async -> Outcome {
        guard !text.isEmpty, text.count <= 8000 else { return .no(text.isEmpty ? "There is no text to type." : "That is too much text at once.") }
        if let element {
            if element.isSecure { return .no("That is a password box. Ask the user to fill it in.") }
            let clicked = await click(view, element, x: nil, y: nil, twice: false, why: "Put the cursor in the text box", onlyClick: true)
            if !clicked.ok { return clicked }
        }
        await bringForward(view.app)
        try? await Task.sleep(for: .milliseconds(120))
        guard let box = Self.focused(view.app), [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField", "AXWebArea"].contains(box.role) else {
            return .no("No text box is in use. Look again and give the item to type into.")
        }
        guard !box.isSecure, !IsSecureEventInputEnabled() else { return .no("A password box is in use, so nothing is typed. Ask the user to fill it in.") }
        if text.contains(where: \.isNewline), !ScreenRules.returnIsSafe(bundleID: view.app.bundleIdentifier, role: box.role, label: box.label, value: text) {
            let sends = !Typist.isCode(text) && ScreenRules.returnSends(app: name(view.app), window: Self.string(view.window, kAXTitleAttribute), label: box.label, request: request)
            guard await confirm("Type text with line breaks in \(name(view.app))?", "A line break may send it.\n\n" + text.prefix(1500), serious: sends) else { return .no("The user said no.") }
            await bringForward(view.app)
        }
        if replace, let all = ScreenRules.key("cmd+a") { stroke(all, view.app); try? await Task.sleep(for: .milliseconds(80)) }
        let began = Date()
        let alone = replace || selectedAll
        selectedAll = false
        for press in Typist.presses(text, alone: alone) {
            if lastTouch > began { return .no("The user took over while you were typing, so only part of the text is there. Look again before going on.") }
            // The box can change under the typing: checked each time, so nothing ends up elsewhere.
            guard !Task.isCancelled, view.app.isActive, !IsSecureEventInputEnabled() else { return .no("Typing stopped halfway, because another app or box took over. Look again.") }
            switch press {
            case .key(let name): if let key = ScreenRules.key(name) { stroke(key, view.app) }
            case .character(let character):
                let units = Array(String(character).utf16)
                for down in [true, false] {
                    let event = CGEvent(keyboardEventSource: Self.source, virtualKey: 0, keyDown: down)
                    event?.flags = []
                    event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                    event?.setIntegerValueField(.eventSourceUserData, value: Self.mark)
                    event?.postToPid(view.app.processIdentifier)
                }
            }
            try? await Task.sleep(for: .milliseconds(Typist.pause(after: press, speed: speed())))
        }
        if alone, Typist.isCode(text) { await undoCorrections(text, box) }
        return await settled("Typed.", view.app)
    }

    /// Auto-correct changes code as it is typed: capitals at the start of a line, curly quotes, long dashes.
    /// If that is the only difference, the text is put back as it was meant.
    private func undoCorrections(_ text: String, _ box: Element) async {
        try? await Task.sleep(for: .milliseconds(150))
        func plain(_ text: String) -> String {
            [("“", "\""), ("”", "\""), ("‘", "'"), ("’", "'"), ("—", "--"), ("…", "...")].reduce(text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
        }
        let now = Self.string(box.ax, kAXValueAttribute)
        guard now.trimmingCharacters(in: .whitespacesAndNewlines) != text.trimmingCharacters(in: .whitespacesAndNewlines), plain(now) == plain(text) else { return }
        AXUIElementSetAttributeValue(box.ax, kAXValueAttribute as CFString, text as CFString)
    }

    private func press(_ text: String, _ view: View, why: String) async -> Outcome {
        guard let key = ScreenRules.key(text) else { return .no("Unknown key \(text)") }
        // These are this app's own shortcuts, one of which says yes to a question.
        if key.flags.contains([.maskControl, .maskAlternate]) { return .no("That shortcut can't be used.") }
        await bringForward(view.app)
        guard let window = Self.window(of: AXUIElementCreateApplication(view.app.processIdentifier)), CFEqual(window, view.window) else { return .no("Another window is in front now. Look again.") }
        let focus = Self.focused(view.app)
        guard focus?.isSecure != true, !IsSecureEventInputEnabled() else { return .no("A password box is in use, so no key is pressed.") }
        let isReturn = Int(key.code) == kVK_Return && key.flags.subtracting(.maskShift).isEmpty
        let care = ScreenRules.care(key)
        var safe = care == .none || isReturn && ScreenRules.returnIsSafe(bundleID: view.app.bundleIdentifier, role: focus?.role ?? "", label: focus?.label ?? "", value: focus?.value ?? "")
        if !safe, care == .unclear, asks() == .unsure {
            safe = await review("Press \(text) in \(name(view.app)), window “\(Self.string(view.window, kAXTitleAttribute))”. In use: \(focus?.role ?? "nothing") \(focus?.label ?? ""). Its reason: \(why)")
        }
        if !safe {
            let deletes = [kVK_Delete, kVK_ForwardDelete].contains(Int(key.code)) && key.flags.contains(.maskCommand)
                && request.range(of: #"\b(delete|remove|trash|erase)\b"#, options: [.regularExpression, .caseInsensitive]) == nil
            let sends = Int(key.code) == kVK_Return && ScreenRules.returnSends(app: name(view.app), window: Self.string(view.window, kAXTitleAttribute), label: focus?.label ?? "", request: request)
            guard await confirm("Press \(text) in \(name(view.app))?", why, serious: deletes || sends) else { return .no("The user said no to that key.") }
            await bringForward(view.app)
        }
        await follow(focus?.frame ?? view.frame)
        guard !Task.isCancelled, view.app.isActive else { return .no("The app isn't in front any more. Look again.") }
        stroke(key, view.app)
        selectedAll = key == ScreenRules.key("cmd+a")
        return await settled("Pressed.", view.app)
    }

    private func scroll(_ view: View, up: Bool, pages: Double) async -> Outcome {
        await bringForward(view.app)
        let point = CGPoint(x: view.frame.midX, y: view.frame.midY)
        guard owner(at: point) == view.app.processIdentifier else { return .no("Another window covers it. Look again.") }
        guard await moveCursor(to: point) else { return .no("Stopped") }
        let own = CGEvent(source: nil)?.location
        defer { giveBack(own) }
        // Scrolling goes to whatever is under the pointer.
        post(CGEvent(mouseEventSource: Self.source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left))
        let steps = Int(min(max(pages, 0.2), 10) * 8), size = Int32(view.frame.height / 9)
        for _ in 0..<max(1, steps) {
            guard !Task.isCancelled else { return .no("Stopped") }
            let event = CGEvent(scrollWheelEvent2Source: Self.source, units: .pixel, wheelCount: 1, wheel1: up ? size : -size, wheel2: 0, wheel3: 0)
            event?.location = point
            post(event)
            try? await Task.sleep(for: .milliseconds(15))
        }
        return await settled("Scrolled.", view.app)
    }

    private func settled(_ text: String, _ app: NSRunningApplication) async -> Outcome {
        try? await Task.sleep(for: .milliseconds(speed() > 0.2 ? 300 : 120))
        return await seen(text, app)
    }

    /// What happened, with a fresh view, so the agent doesn't have to ask for one.
    private func seen(_ text: String, _ app: NSRunningApplication) async -> Outcome {
        guard !Task.isCancelled else { return .no("Stopped") }
        var now = await look(name(app))
        now.text = now.ok ? text + "\n" + now.text : text + " A new view isn't there yet: " + now.text
        now.ok = true
        return now
    }

    /// Marks places in the newest view for the user. Nothing in the app is touched.
    private func draw(_ marks: [[String: Any]], _ view: View) -> Outcome {
        let scale = CGFloat(view.picture.width) / view.frame.width
        let shown = marks.prefix(6).compactMap { mark -> ScreenMark? in
            guard let shape = ScreenMark.Shape(rawValue: mark["shape"] as? String ?? "") else { return nil }
            let text = String((mark["text"] as? String ?? "").prefix(160))
            let color = ScreenMark.colors[mark["color"] as? String ?? ""] ?? ScreenMark(shape: .note, frame: .zero, text: "").color
            if let item = (mark["item"] as? NSNumber)?.intValue, view.elements.indices.contains(item - 1) { return ScreenMark(shape: shape, frame: view.elements[item - 1].frame, text: text, color: color) }
            guard let x = (mark["x"] as? NSNumber)?.doubleValue, let y = (mark["y"] as? NSNumber)?.doubleValue else { return nil }
            let point = CGPoint(x: view.frame.minX + x / scale, y: view.frame.minY + y / scale)
            return view.frame.contains(point) ? ScreenMark(shape: shape, frame: CGRect(x: point.x - 18, y: point.y - 18, width: 36, height: 36), text: text, color: color) : nil
        }
        guard shown.count == marks.count else { return .no("Each mark needs a shape and an item of the view, or x and y inside it.") }
        overlay.draw(shown)
        return Outcome(ok: true, text: shown.isEmpty ? "Drawings removed." : "The user sees it now.")
    }

    /// Naming an app in your request is a yes to using it. Any other app is asked about first.
    private func permitted(_ app: String, _ title: String, _ detail: String) async -> Bool {
        if ScreenRules.isNamed(app, in: request) { return true }
        if isDraft { return false }
        return await confirm(title, detail, serious: false)
    }

    /// Asks you, unless your setting says this needs no question.
    private func confirm(_ title: String, _ detail: String, serious: Bool) async -> Bool {
        switch asks() {
        case .never: return true
        case .serious: return serious ? await ask(title, detail) : true
        case .unsure: return await ask(title, detail)
        }
    }

    // MARK: Has the screen changed?

    /// Why a click would no longer hit what the agent saw, or nil if it would.
    private func changed(_ view: View, _ element: Element?, at point: CGPoint) async -> String? {
        let gone = "The screen changed since you looked, so nothing was clicked. Look again."
        guard let frame = Self.frame(view.window), abs(frame.minX - view.frame.minX) < 2, abs(frame.minY - view.frame.minY) < 2,
              abs(frame.width - view.frame.width) < 2, abs(frame.height - view.frame.height) < 2 else { return gone }
        if let element {
            guard let now = Self.read(element.ax), now.role == element.role, now.label == element.label,
                  abs(now.frame.midX - element.frame.midX) < 4, abs(now.frame.midY - element.frame.midY) < 4 else { return gone }
            return nil
        }
        // No name to compare, so the picture around the spot must be the same.
        guard let picture = await Self.picture(view.app, view.frame), picture.width == view.picture.width, picture.height == view.picture.height else { return gone }
        let scale = CGFloat(picture.width) / view.frame.width
        let area = CGRect(x: (point.x - view.frame.minX) * scale - 60, y: (point.y - view.frame.minY) * scale - 30, width: 120, height: 60)
            .intersection(CGRect(x: 0, y: 0, width: picture.width, height: picture.height)).integral
        guard let before = Self.grey(view.picture, area), let after = Self.grey(picture, area) else { return gone }
        let difference = zip(before, after).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) } / max(1, before.count)
        return difference > 12 ? gone : nil
    }

    nonisolated private static func grey(_ image: CGImage, _ area: CGRect) -> [UInt8]? {
        guard let part = image.cropping(to: area) else { return nil }
        var pixels = [UInt8](repeating: 0, count: 32 * 16)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: 32, height: 16, bitsPerComponent: 8, bytesPerRow: 32,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(part, in: CGRect(x: 0, y: 0, width: 32, height: 16))
            return true
        }
        return drawn ? pixels : nil
    }

    // MARK: You come first

    /// Notices when you use the mouse or the keyboard in any app.
    private func watchUser() {
        guard monitor == nil else { return }
        pointer = NSEvent.mouseLocation
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown]) { [weak self] event in
            guard !Self.isOurs(event) else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = NSEvent.mouseLocation
                // A nudge of the desk doesn't count.
                if event.type == .mouseMoved, hypot(now.x - self.pointer.x, now.y - self.pointer.y) < 6 { return }
                self.pointer = now
                self.lastUser = Date()
                if [.leftMouseDown, .rightMouseDown, .keyDown].contains(event.type) { self.lastTouch = Date() }
            }
        }
    }

    /// Waits until you haven't touched anything for a moment. False if the task was stopped meanwhile.
    private func userPaused() async -> Bool {
        let quiet = 1.2
        if Date().timeIntervalSince(lastUser) < quiet {
            paused(true)
            defer { paused(false) }
            while Date().timeIntervalSince(lastUser) < quiet, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
        }
        return !Task.isCancelled
    }

    // MARK: Events

    private func post(_ event: CGEvent?) {
        event?.setIntegerValueField(.eventSourceUserData, value: Self.mark)
        event?.post(tap: .cghidEventTap)
        pointer = NSEvent.mouseLocation
    }

    /// Goes straight to the app, so it can't trigger shortcuts of other apps.
    private func stroke(_ key: ScreenRules.Key, _ app: NSRunningApplication) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: Self.source, virtualKey: key.code, keyDown: down)
            event?.flags = key.flags
            event?.setIntegerValueField(.eventSourceUserData, value: Self.mark)
            event?.postToPid(app.processIdentifier)
        }
    }

    // MARK: Apps

    private func running(_ wanted: String) -> NSRunningApplication? {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        if wanted.isEmpty { return NSWorkspace.shared.frontmostApplication.flatMap { $0.processIdentifier == getpid() ? nil : $0 } }
        let name = wanted.lowercased().replacingOccurrences(of: ".app", with: "")
        return apps.first { $0.localizedName?.lowercased() == name } ?? apps.first { $0.localizedName?.lowercased().hasSuffix(" " + name) ?? false }
    }

    /// The app with this name, or whose name ends with it: "Chrome" finds Google Chrome.
    private static func installed(_ name: String) -> URL? {
        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "")
        guard !wanted.isEmpty, !wanted.contains("/") else { return nil }
        let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
                       FileManager.default.homeDirectoryForCurrentUser.path + "/Applications"]
        let apps = folders.flatMap { (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: $0), includingPropertiesForKeys: nil)) ?? [] }.filter { $0.pathExtension == "app" }
        func title(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent.lowercased() }
        return apps.first { title($0) == wanted } ?? apps.first { title($0).hasSuffix(" " + wanted) }
    }

    private func bringForward(_ app: NSRunningApplication) async {
        if app.isActive { return }
        app.activate()
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        for _ in 0..<15 where !app.isActive { try? await Task.sleep(for: .milliseconds(80)) }
    }

    /// The app that owns the topmost window at a point. Our own panel counts as in the way.
    private func owner(at point: CGPoint) -> pid_t? {
        // The Dock keeps a clear window over the whole screen, so only its icons count.
        let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
        var hit: AXUIElement?, hitOwner: pid_t = 0
        if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success, let hit { AXUIElementGetPid(hit, &hitOwner) }
        if let dock, hitOwner == dock { return dock }
        let drawings = overlay.number
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
        return list.first {
            guard $0[kCGWindowNumber] as? Int != drawings, $0[kCGWindowOwnerPID] as? pid_t != dock, let box = $0[kCGWindowBounds] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: box), $0[kCGWindowAlpha] as? Double ?? 1 > 0 else { return false }
            return frame.contains(point)
        }?[kCGWindowOwnerPID] as? pid_t
    }

    /// A picture of one window with the menus and sheets of its app, and nothing of other apps.
    nonisolated private static func picture(_ app: NSRunningApplication, _ frame: CGRect) async -> CGImage? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let owner = content.applications.first(where: { $0.processID == app.processIdentifier }),
              let display = content.displays.max(by: { area($0.frame, frame) < area($1.frame, frame) }) else { return nil }
        let filter = SCContentFilter(display: display, including: [owner], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.sourceRect = frame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        let ratio = min(1, 1280 / max(frame.width, frame.height, 1))
        config.width = max(2, Int(frame.width * ratio))
        config.height = max(2, Int(frame.height * ratio))
        config.showsCursor = false
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    nonisolated private static func area(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let both = a.intersection(b)
        return both.isNull ? 0 : both.width * both.height
    }

    // MARK: Accessibility

    nonisolated private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    nonisolated private static func string(_ element: AXUIElement, _ name: String) -> String {
        let found = value(element, name)
        return (found as? String ?? (found as? NSNumber)?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static func child(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let found = value(element, name), CFGetTypeID(found) == AXUIElementGetTypeID() else { return nil }
        return (found as! AXUIElement)
    }

    nonisolated private static func window(of app: AXUIElement) -> AXUIElement? {
        child(app, kAXFocusedWindowAttribute) ?? child(app, kAXMainWindowAttribute) ?? (value(app, kAXWindowsAttribute) as? [AXUIElement])?.first
    }

    nonisolated private static func frame(_ element: AXUIElement) -> CGRect? {
        guard let place = value(element, kAXPositionAttribute), let extent = value(element, kAXSizeAttribute),
              CFGetTypeID(place) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(place as! AXValue, .cgPoint, &point)
        AXValueGetValue(extent as! AXValue, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }

    nonisolated private static func read(_ element: AXUIElement) -> Element? {
        let role = string(element, kAXRoleAttribute)
        guard !role.isEmpty, let frame = frame(element) else { return nil }
        let secure = string(element, kAXSubroleAttribute) == kAXSecureTextFieldSubrole
        var label = [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue", kAXHelpAttribute].lazy.map { string(element, $0) }.first { !$0.isEmpty } ?? ""
        if label.isEmpty, let title = child(element, kAXTitleUIElementAttribute) { label = [string(title, kAXValueAttribute), string(title, kAXTitleAttribute)].first { !$0.isEmpty } ?? "" }
        // Links and buttons on web pages often keep their words in a child.
        if label.isEmpty, [kAXButtonRole, "AXLink", kAXMenuItemRole, kAXCellRole].contains(role) {
            label = (value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(4)
                .map { [string($0, kAXValueAttribute), string($0, kAXTitleAttribute), string($0, kAXDescriptionAttribute)].first { !$0.isEmpty } ?? "" }
                .filter { !$0.isEmpty }.joined(separator: " ")
        }
        return Element(ax: element, role: role, label: label, value: secure ? "" : string(element, kAXValueAttribute), frame: frame, isSecure: secure)
    }

    nonisolated private static func focused(_ app: NSRunningApplication) -> Element? {
        child(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedUIElementAttribute).flatMap(read)
    }

    nonisolated private static func element(at point: CGPoint, app: NSRunningApplication) -> Element? {
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(app.processIdentifier), Float(point.x), Float(point.y), &found) == .success else { return nil }
        return found.flatMap(read)
    }

    nonisolated private static let useful: Set<String> = [
        kAXButtonRole, kAXTextFieldRole, kAXTextAreaRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole, kAXMenuButtonRole,
        kAXComboBoxRole, kAXSliderRole, kAXMenuItemRole, kAXDisclosureTriangleRole, kAXStaticTextRole, "AXLink", "AXHeading", "AXSearchField", "AXTab", kAXIncrementorRole
    ]

    /// Everything useful in a window, nearest first, up to 180 things.
    nonisolated private static func elements(in window: AXUIElement, app: AXUIElement, frame: CGRect) -> [Element] {
        var queue = [window], found: [Element] = [], seen = 0
        let deadline = Date().addingTimeInterval(4)
        while !queue.isEmpty, seen < 4000, found.count < 180, Date() < deadline {
            let next = queue.removeFirst()
            seen += 1
            let role = string(next, kAXRoleAttribute)
            if useful.contains(role), let item = read(next), item.frame.width > 1, item.frame.height > 1,
               item.role == kAXMenuItemRole || frame.intersects(item.frame),
               !(item.role == kAXStaticTextRole && item.value.isEmpty && item.label.isEmpty) { found.append(item) }
            if role == kAXStaticTextRole { continue }
            queue += value(next, "AXVisibleChildren") as? [AXUIElement] ?? value(next, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        return found
    }
}
