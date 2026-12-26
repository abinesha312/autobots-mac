import AppKit
import SwiftUI

/// One thing drawn over the user's screen. Places are in points from the top left of the main screen.
struct ScreenMark: Identifiable {
    enum Shape: String { case circle, box, arrow, note }
    let id = UUID()
    var shape: Shape
    var frame: CGRect
    var text: String
    var color = Color.coral

    static let colors: [String: Color] = ["red": .red, "yellow": .yellow, "green": .green, "blue": .blue, "purple": .purple, "white": .white, "black": .black]
}

final class OverlayModel: ObservableObject {
    @Published var marks: [ScreenMark] = []
    /// Where the last click was, for the ring around it.
    @Published var click = CGPoint.zero
    @Published var clicks = 0
    /// The agent's own cursor; nil while Autobots is off.
    @Published var cursor: CGPoint?
    @Published var look = PointerLook()
    @Published var caption = ""
    /// Top left of the overlay on the desktop.
    @Published var origin = CGPoint.zero
}

/// The agent's own cursor, its drawings, and a ring where it clicks. Clicks go through it, except on a small close button.
@MainActor
final class ScreenOverlay {
    private let model = OverlayModel()
    private var window: NSPanel?
    private var closer: NSPanel?
    private var captions: NSPanel?
    var isHiddenFromSharing = false { didSet { [window, closer, captions].forEach { $0?.sharingType = isHiddenFromSharing ? .none : .readOnly } } }

    nonisolated init() {}

    var hasMarks: Bool { !model.marks.isEmpty }
    var pictureWindow: NSWindow? { window }
    /// Never counts as covering an app: clicks go through it.
    var number: Int? { window?.windowNumber }

    /// Desktop height, to turn macOS's bottom-left places into top-left ones.
    static var height: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    /// Covers the screen that holds a point.
    private func cover(_ point: CGPoint) {
        let flipped = NSPoint(x: point.x, y: Self.height - point.y)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(flipped) }) ?? NSScreen.main else { return }
        let window = window ?? {
            let new = Self.panel(OverlayView(model: model))
            new.ignoresMouseEvents = true
            self.window = new
            return new
        }()
        window.sharingType = isHiddenFromSharing ? .none : .readOnly
        window.setFrame(screen.frame, display: true)
        model.origin = CGPoint(x: screen.frame.minX, y: Self.height - screen.frame.maxY)
        window.orderFrontRegardless()
    }

    private static func panel<Content: View>(_ content: Content) -> NSPanel {
        let new = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        new.isOpaque = false
        new.backgroundColor = .clear
        new.hasShadow = false
        new.hidesOnDeactivate = false
        new.isReleasedWhenClosed = false
        new.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1) // menus would cover the cursor
        new.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let hosting = NSHostingView(rootView: content)
        hosting.sizingOptions = []
        new.contentView = hosting
        return new
    }

    /// Shows one caption near the bottom of the screen; nil takes captions away.
    func caption(_ text: String?, onClose: (() -> Void)? = nil) {
        guard let text else { captions?.orderOut(nil); return }
        model.caption = text
        if let onClose {
            captions?.orderOut(nil)
            captions = Self.panel(CaptionView(model: model) { [weak self] in onClose(); self?.captions?.orderOut(nil) })
        }
        guard let captions, let area = NSScreen.main?.visibleFrame else { return }
        captions.sharingType = isHiddenFromSharing ? .none : .readOnly
        let width = min(760, area.width - 80)
        captions.setFrame(NSRect(x: area.midX - width / 2, y: area.minY + 40, width: width, height: 110), display: true)
        captions.orderFrontRegardless()
    }
    var captionWindow: NSWindow? { captions }

    /// Glides the agent's cursor to a place and waits until it is there. It first appears where your pointer is.
    func move(to point: CGPoint, seconds: Double) async {
        if model.cursor == nil {
            showCursor()
            try? await Task.sleep(for: .milliseconds(60))
        }
        cover(point)
        model.look = PointerLook()
        guard seconds > 0, let start = model.cursor else { model.cursor = point; return }
        // A slight curve, slow at both ends, like a hand.
        let far = hypot(point.x - start.x, point.y - start.y), bend = min(far * 0.08, 36), began = Date()
        while !Task.isCancelled {
            let t = min(Date().timeIntervalSince(began) / seconds, 1), eased = t * t * (3 - 2 * t), side = far > 0 ? sin(.pi * eased) * bend / far : 0
            model.cursor = CGPoint(x: start.x + (point.x - start.x) * eased + (point.y - start.y) * side,
                                   y: start.y + (point.y - start.y) * eased - (point.x - start.x) * side)
            if t >= 1 { break }
            try? await Task.sleep(for: .milliseconds(12))
        }
    }
    var cursor: CGPoint? { model.cursor }

    /// Puts the agent's cursor next to yours. It stays on the screen until hideCursor.
    func showCursor() {
        guard model.cursor == nil else { return }
        let mouse = NSEvent.mouseLocation
        let point = CGPoint(x: mouse.x + 36, y: Self.height - mouse.y)
        cover(CGPoint(x: mouse.x, y: point.y))
        model.look = PointerLook()
        model.cursor = point
    }

    /// Takes the cursor away, once Autobots is turned off.
    func hideCursor() {
        model.cursor = nil
        if model.marks.isEmpty { window?.orderOut(nil) }
    }

    /// A ring that spreads from a click, so you can follow what is pressed.
    func ring(at point: CGPoint) {
        cover(point)
        model.click = point
        model.clicks += 1
    }

    /// Replaces the drawings. They stay until the next ones, the ✕, or the next action in the app.
    func draw(_ marks: [ScreenMark]) {
        model.marks = marks
        guard let first = marks.first else {
            closer?.orderOut(nil)
            if model.cursor == nil { window?.orderOut(nil) }
            return
        }
        cover(CGPoint(x: first.frame.midX, y: first.frame.midY))
        let closer = closer ?? {
            let new = Self.panel(CloseMarks { [weak self] in self?.draw([]) })
            self.closer = new
            return new
        }()
        closer.sharingType = isHiddenFromSharing ? .none : .readOnly
        closer.setFrame(NSRect(x: first.frame.maxX + 8, y: Self.height - first.frame.minY - 4, width: 24, height: 24), display: true)
        closer.orderFrontRegardless()
    }
}

private struct CaptionView: View {
    @ObservedObject var model: OverlayModel
    let close: () -> Void
    var body: some View {
        VStack {
            Spacer(minLength: 0)
            HStack(alignment: .top, spacing: 10) {
                Text(model.caption).font(.system(size: 21, weight: .semibold)).foregroundStyle(Color.cream).multilineTextAlignment(.center).lineLimit(3).truncationMode(.head)
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Color.cream.opacity(0.7)) }
                    .buttonStyle(.plain).accessibilityLabel("Turn captions off")
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color.navy.opacity(0.92)))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct CloseMarks: View {
    let close: () -> Void
    var body: some View {
        Button(action: close) {
            Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Color.cream)
                .frame(width: 22, height: 22).background(Circle().fill(Color.panel)).overlay(Circle().strokeBorder(Color.cream.opacity(0.5)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove the drawings")
    }
}

/// Your pointer's size and colours, from System Settings > Accessibility > Display > Pointer.
struct PointerLook {
    var size: CGFloat = 1
    /// Nil for the standard black and white.
    var fill: Color?
    var outline: Color?

    init() {
        let place = "com.apple.universalaccess" as CFString
        CFPreferencesAppSynchronize(place)
        func value(_ key: String) -> Any? { CFPreferencesCopyAppValue(key as CFString, place) }
        func color(_ key: String) -> Color? {
            guard let parts = value(key) as? [String: Any], let red = parts["red"] as? Double, let green = parts["green"] as? Double, let blue = parts["blue"] as? Double else { return nil }
            return Color(red: red, green: green, blue: blue, opacity: parts["alpha"] as? Double ?? 1)
        }
        size = min(max(value("mouseDriverCursorSize") as? Double ?? 1, 1), 4)
        fill = color("cursorFill")
        outline = color("cursorOutline")
    }
}

/// The same pointer as yours. Its tip is at the top left corner.
struct AgentCursor: View {
    var look = PointerLook()

    private struct Arrow: Shape {
        func path(in box: CGRect) -> Path {
            var path = Path()
            path.addLines([(0, 0), (0, 0.86), (0.235, 0.655), (0.385, 1), (0.545, 0.93), (0.395, 0.59), (0.7, 0.59)].map { CGPoint(x: $0.0 * box.height, y: $0.1 * box.height) })
            path.closeSubpath()
            return path
        }
    }

    var body: some View {
        if look.fill == nil, look.outline == nil {
            let arrow = NSCursor.arrow
            Image(nsImage: arrow.image).resizable()
                .frame(width: arrow.image.size.width * look.size, height: arrow.image.size.height * look.size)
                .offset(x: -arrow.hotSpot.x * look.size, y: -arrow.hotSpot.y * look.size)
        } else {
            Arrow().fill(look.fill ?? .black)
                .overlay(Arrow().stroke(look.outline ?? .white, style: StrokeStyle(lineWidth: 1.3 * look.size, lineJoin: .round)))
                .frame(width: 12 * look.size, height: 17 * look.size)
                .shadow(color: .black.opacity(0.35), radius: 1.5, y: 1)
        }
    }
}

private struct OverlayView: View {
    @ObservedObject var model: OverlayModel
    @State private var ripple = 1.0

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(model.marks) { mark in drawing(mark, mark.frame.offsetBy(dx: -model.origin.x, dy: -model.origin.y)) }
            Circle().stroke(Color.brand, lineWidth: 5).frame(width: 60, height: 60)
                .scaleEffect(0.3 + ripple).opacity(1 - ripple)
                .offset(x: model.click.x - model.origin.x - 30, y: model.click.y - model.origin.y - 30)
            if let point = model.cursor {
                // The glow tells it from your own pointer.
                Circle().fill(RadialGradient(colors: [Color.coral.opacity(0.75), Color.coral.opacity(0.28), .clear], center: .center, startRadius: 3, endRadius: 30))
                    .overlay(Circle().strokeBorder(Color.coral, lineWidth: 2).padding(11))
                    .frame(width: 60, height: 60)
                    .offset(x: point.x - model.origin.x - 30 + 4, y: point.y - model.origin.y - 30 + 7)
                AgentCursor(look: model.look)
                    // Its tip is the point.
                    .offset(x: point.x - model.origin.x, y: point.y - model.origin.y)
            }
        }
        .ignoresSafeArea()
        .onChange(of: model.clicks) {
            ripple = 0
            withAnimation(.easeOut(duration: 0.6)) { ripple = 1 }
        }
    }

    @ViewBuilder private func drawing(_ mark: ScreenMark, _ frame: CGRect) -> some View {
        let ink = mark.color
        switch mark.shape {
        case .circle:
            Ellipse().stroke(ink, lineWidth: 4).shadow(color: .black.opacity(0.35), radius: 3)
                .frame(width: frame.width + 22, height: frame.height + 18).offset(x: frame.minX - 11, y: frame.minY - 9)
        case .box:
            RoundedRectangle(cornerRadius: 8).stroke(ink, lineWidth: 4).shadow(color: .black.opacity(0.35), radius: 3)
                .frame(width: frame.width + 14, height: frame.height + 12).offset(x: frame.minX - 7, y: frame.minY - 6)
        case .arrow:
            Image(systemName: "arrow.down.right").font(.system(size: 44, weight: .heavy)).foregroundStyle(ink).shadow(color: .black.opacity(0.35), radius: 3)
                .frame(width: 50, height: 50).offset(x: frame.minX - 48, y: frame.minY - 46)
        case .note: EmptyView()
        }
        if !mark.text.isEmpty {
            Text(mark.text).font(.system(size: 14, weight: .semibold)).foregroundStyle(Color.cream)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.panel)).overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(ink.opacity(0.8)))
                .frame(maxWidth: 260, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                .offset(x: max(8, frame.minX - 4), y: mark.shape == .note ? frame.minY : frame.maxY + 16)
        }
    }
}
