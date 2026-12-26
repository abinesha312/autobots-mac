import AppKit
import AVFoundation
import ScreenCaptureKit

/// The live conversation: your voice and screen go out all the time, and a voice comes back.
/// The backend holds the connection to OpenAI; this class feeds it.
final class LiveLink: ObservableObject {
    enum State: Equatable { case off, starting, on }

    @Published private(set) var state = State.off
    /// Why it isn't on, until the next try.
    @Published private(set) var problem = ""

    weak var agent: AgentStore?
    private let queue = DispatchQueue(label: "app.autobots.live-voice")
    private let encoder = PCM16Encoder() // only on `queue`
    private var pending = Data()
    private var wanted = false
    private var resting = false
    private var tries = 0
    private var lastWords = Date()
    private var screenTask: Task<Void, Never>?
    private var frontApp = ""

    private var audio: AudioMonitor? { agent?.owner?.audioMonitor }

    /// Starts or ends it. Ending also ends OpenAI's charge per minute.
    func set(_ on: Bool) {
        resting = false
        guard on != wanted else { return }
        wanted = on
        tries = 0
        on ? start() : stop()
    }

    private func start() {
        guard wanted, state == .off, let agent, agent.isConnected else { return }
        state = .starting
        problem = ""
        Task { @MainActor in
            var message: [String: Any] = ["type": "live_start", "instructions": agent.instructions, "speaks": agent.speaksReplies]
            let key = await agent.openAIKey()
            if !key.isEmpty { message["api_key"] = key }
            guard self.wanted else { return self.state = .off }
            agent.send(message)
        }
    }

    /// Back from its rest, because you are talking again.
    func wake() { if resting { set(true) } }

    /// Some choices only count from the start of a conversation.
    func restart() {
        guard wanted else { return }
        set(false)
        set(true)
    }

    private func stop() {
        agent?.send(["type": "live_stop"])
        ended()
    }

    private func ended() {
        state = .off
        screenTask?.cancel()
        screenTask = nil
        audio?.setHandler(.live, nil)
        audio?.cancelsEcho = false
        audio?.hush()
    }

    /// The agent's connection came or went.
    func connectionChanged(_ on: Bool) { on ? start() : ended() }

    /// News from the backend about the conversation itself.
    func handle(state new: String, text: String) {
        switch new {
        case "on":
            guard wanted else { return stop() }
            state = .on
            tries = 0
            lastWords = Date()
            audio?.cancelsEcho = agent?.speaksReplies == true
            audio?.setHandler(.live) { [weak self] buffer, _ in self?.hear(buffer) }
            watchScreen()
        default:
            ended()
            problem = text
            guard wanted else { return }
            tries += 1
            if tries <= 3 {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(tries) * 2) { [weak self] in self?.start() }
            } else if !text.isEmpty { agent?.owner?.show(notice: text) }
        }
    }

    func wordsHeard() { lastWords = Date() }

    /// Sound from the voice, as 24 kHz samples.
    func play(_ pcm: Data) {
        guard state == .on, agent?.speaksReplies == true else { return }
        audio?.play(pcm)
    }

    private func hear(_ buffer: AVAudioPCMBuffer) {
        queue.async { [weak self] in
            guard let self, let pcm = self.encoder.encode(buffer) else { return }
            self.pending.append(pcm)
            guard self.pending.count >= 1_920 else { return } // 40 ms
            let data = Data([1]) + self.pending
            self.pending = Data()
            DispatchQueue.main.async { if self.agent?.owner?.micMuted == false { self.agent?.send(raw: data) } }
        }
    }

    // MARK: Screen

    /// Sends the screen when it changes, up to four times a second.
    private func watchScreen() {
        guard CGPreflightScreenCaptureAccess() else { return }
        screenTask?.cancel()
        screenTask = Task { @MainActor [weak self] in
            var last: [UInt8] = [], sent = Date.distantPast
            while !Task.isCancelled, let self, self.state == .on {
                // Nobody has talked for a long time: rest, so it doesn't cost anything.
                if Date().timeIntervalSince(self.lastWords) > 600, self.agent?.isRunning == false {
                    self.wanted = false
                    self.stop()
                    self.resting = true
                    self.problem = "Live is resting. Talk to wake it."
                    return
                }
                let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
                if app != self.frontApp {
                    self.frontApp = app
                    self.agent?.send(["type": "live_note", "text": "The app in front is now \(app)."])
                }
                if let picture = await ScreenFeed.picture() {
                    let print = ScreenFeed.fingerprint(picture)
                    if print != last || Date().timeIntervalSince(sent) > 5,
                       let jpeg = await Task.detached(operation: { ScreenFeed.jpeg(picture, quality: 0.6) }).value, !Task.isCancelled {
                        last = print
                        sent = Date()
                        self.agent?.send(raw: Data([2]) + jpeg)
                    }
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }
}

/// Pictures of what you see: the display in use in full, the others small beside it.
enum ScreenFeed {
    /// Password apps are never in the picture.
    static let hidden = ["com.apple.keychainaccess", "com.apple.passwords", "com.1password", "com.agilebits.", "com.bitwarden",
                         "com.lastpass", "com.dashlane", "org.keepassxc", "com.apple.securityagent", "app.autobots"]

    static func isHidden(_ bundleID: String) -> Bool { hidden.contains { bundleID.lowercased().hasPrefix($0) } }

    @MainActor static func picture() async -> CGImage? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return nil }
        let apps = content.applications.filter { isHidden($0.bundleIdentifier) }
        let mouse = CGEvent(source: nil)?.location ?? .zero
        let active = content.displays.first { $0.frame.contains(mouse) } ?? content.displays.first
        guard let active, let main = await shot(active, apps, width: 1280) else { return nil }
        var others: [CGImage] = []
        for display in content.displays where display.displayID != active.displayID {
            if let image = await shot(display, apps, width: 400) { others.append(image) }
        }
        return others.isEmpty ? main : tile(main, others)
    }

    private static func shot(_ display: SCDisplay, _ apps: [SCRunningApplication], width: Int) async -> CGImage? {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = width * display.height / max(display.width, 1)
        config.showsCursor = true
        return try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingApplications: apps, exceptingWindows: []), configuration: config)
    }

    /// The main picture with the small ones in a column on its right.
    static func tile(_ main: CGImage, _ others: [CGImage]) -> CGImage? {
        let side = others.map(\.width).max() ?? 0
        guard let context = CGContext(data: nil, width: main.width + side, height: main.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.draw(main, in: CGRect(x: 0, y: 0, width: main.width, height: main.height))
        var top = main.height
        for image in others {
            top -= image.height
            context.draw(image, in: CGRect(x: main.width, y: top, width: image.width, height: image.height))
        }
        return context.makeImage()
    }

    /// A tiny grey copy, to tell whether anything changed.
    static func fingerprint(_ image: CGImage) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: 96 * 60)
        pixels.withUnsafeMutableBytes { bytes in
            let context = CGContext(data: bytes.baseAddress, width: 96, height: 60, bitsPerComponent: 8, bytesPerRow: 96,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: 96, height: 60))
        }
        return pixels
    }

    static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: quality])
    }
}
