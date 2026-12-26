import AppKit
import SwiftUI

/// Where the small panel sits. It hangs from its bar, and opens upwards when there is no room below.
struct PanelLayout: Equatable {
    static let barHeight: CGFloat = 46

    var opensUp: Bool
    var frame: CGRect

    /// `place` is the middle of the bar as a part of the free screen: 0.5, 0 is the top centre.
    init(area: CGRect, place: CGPoint, size: CGSize) {
        let margin: CGFloat = 8
        let width = min(size.width, area.width - 2 * margin), high = max(size.height, Self.barHeight)
        let left = area.minX + margin, right = area.maxX - margin - width
        let x = min(max(area.minX + place.x * area.width - width / 2, left), max(left, right))
        let top = min(max(area.maxY - place.y * area.height, area.minY + margin + Self.barHeight), area.maxY - margin)
        opensUp = top - high < area.minY + margin && area.maxY - top > top - Self.barHeight - area.minY
        let y = opensUp ? top - Self.barHeight : top - high
        frame = CGRect(x: x.rounded(), y: y.rounded(), width: width, height: high)
    }

    /// The bar alone, which stays put while the rest opens and closes.
    var bar: CGRect {
        CGRect(x: frame.minX, y: opensUp ? frame.minY : frame.maxY - Self.barHeight, width: frame.width, height: Self.barHeight)
    }
}

/// The whole app uses three colours, and lighter mixes of them.
extension Color {
    static let navy = Color(red: 0x14 / 255, green: 0x21 / 255, blue: 0x3D / 255)
    static let cream = Color(red: 0xF4 / 255, green: 0xED / 255, blue: 0xE0 / 255)
    static let coral = Color(red: 1, green: 0x6B / 255, blue: 0x58 / 255)

    static let panel = navy, brand = coral, action = coral, cue = coral, bad = coral, live = cream
    static let quiet = cream.opacity(0.75)
}

/// The app's sign: a cream thunderbolt with two steps.
struct Bolt: View {
    private struct Edge: Shape {
        static let points: [(CGFloat, CGFloat)] = [(9.5, 0), (2.4, 9.4), (6.8, 9.4), (2.9, 16.2), (6.6, 16.2), (3.6, 24),
                                                   (15.4, 13), (11, 13), (17.2, 6.2), (12.6, 6.2), (17.6, 0)]
        func path(in box: CGRect) -> Path {
            let scale = min(box.width / 15.2, box.height / 24)
            return Path { path in
                path.addLines(Self.points.map { CGPoint(x: box.midX + ($0.0 - 10) * scale, y: box.midY + ($0.1 - 12) * scale) })
                path.closeSubpath()
            }
        }
    }

    var body: some View { Edge().fill(Color.cream).accessibilityHidden(true) }

    /// For the menu bar: on navy, because cream alone can't be seen on a light menu bar.
    @MainActor static let menuImage: NSImage = {
        let renderer = ImageRenderer(content: Bolt().frame(width: 12, height: 16).frame(width: 20, height: 19)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.navy)))
        renderer.scale = 3
        let image = renderer.nsImage ?? NSImage()
        image.isTemplate = false
        return image
    }()
}
