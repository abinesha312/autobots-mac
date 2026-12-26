import AppKit
import SwiftUI

struct ChipStyle: ButtonStyle {
    var on = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(on ? Color.navy : Color.cream.opacity(0.9))
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(Capsule().fill(on ? Color.action : Color.cream.opacity(configuration.isPressed ? 0.24 : 0.11)))
            .contentShape(Capsule())
    }
}

// MARK: - Text box that works in a panel which never takes focus

private final class KeyboardTextField: NSTextField {
    override func mouseDown(with event: NSEvent) {
        guard (window as? SidePanel)?.startTyping(in: self) ?? true else { return }
        super.mouseDown(with: event)
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct PanelTextField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var onSubmit: () -> Void = {}

    func makeNSView(context: Context) -> NSTextField {
        let field = KeyboardTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 12)
        field.textColor = NSColor(.cream)
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor(.quiet)
        ])
        field.setAccessibilityLabel(placeholder)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PanelTextField
        init(_ parent: PanelTextField) { self.parent = parent }

        func controlTextDidChange(_ note: Notification) {
            if let field = note.object as? NSTextField { parent.text = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
                (control.window as? SidePanel)?.stopTyping() // later keys belong to the app behind
            case #selector(NSResponder.cancelOperation(_:)): (control.window as? SidePanel)?.stopTyping()
            default: return false
            }
            return true
        }
    }
}
