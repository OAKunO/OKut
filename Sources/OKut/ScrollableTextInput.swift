import AppKit
import SwiftUI

/// Grows through the requested number of lines, then scrolls inside the editor.
struct ScrollableTextInput: View {
    @Binding var text: String
    let placeholder: String
    let label: String
    let lines: ClosedRange<Int>
    var focusRequest = 0
    var submit: (() -> Void)?

    var body: some View {
        // The zero-width space also measures the empty line after a trailing newline.
        Text(verbatim: text.isEmpty ? placeholder : text + "\u{200B}")
            .lineLimit(lines)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hidden()
            .accessibilityHidden(true)
            .overlay {
                NativeTextInput(text: $text, placeholder: placeholder, label: label, focusRequest: focusRequest, submit: submit)
            }
            .font(.system(size: NSFont.systemFontSize))
    }
}

private struct NativeTextInput: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let label: String
    let focusRequest: Int
    let submit: (() -> Void)?

    final class InputView: NSTextView {
        var submit: (() -> Void)?
        var placeholder = "" {
            didSet { if oldValue != placeholder { needsDisplay = true } }
        }

        override func draw(_ dirtyRect: NSRect) {
            if string.isEmpty && !hasMarkedText(), let font, let textContainer {
                let hint = NSAttributedString(string: placeholder, attributes: [
                    .font: font, .foregroundColor: NSColor.secondaryLabelColor
                ])
                hint.draw(with: NSRect(origin: textContainerOrigin, size: CGSize(width: textContainer.size.width,
                                                                                height: bounds.height)),
                          options: [.usesLineFragmentOrigin, .usesFontLeading])
            }
            super.draw(dirtyRect)
        }

        // A composing input method can update its marked range before the SwiftUI binding changes.
        // Redraw the full hint, including the tail beyond the new characters.
        override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
            super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
            needsDisplay = true
        }

        override func unmarkText() {
            super.unmarkText()
            needsDisplay = true
        }

        override func didChangeText() {
            super.didChangeText()
            needsDisplay = true
        }

        override func keyDown(with event: NSEvent) {
            if let submit, [36, 76].contains(event.keyCode), !hasMarkedText(),
               event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                submit()
                return
            }
            super.keyDown(with: event)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: NativeTextInput
        var lastFocusRequest = 0
        init(_ parent: NativeTextInput) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            if let view = notification.object as? NSTextView { parent.text = view.string }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        let view = InputView(frame: .zero)
        view.isRichText = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.font = .systemFont(ofSize: NSFont.systemFontSize)
        view.textColor = NSColor(Style.ink)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.lineFragmentPadding = 0
        view.textContainerInset = .zero
        view.setAccessibilityLabel(label)
        view.delegate = context.coordinator
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? InputView else { return }
        context.coordinator.parent = self
        view.submit = submit
        view.placeholder = placeholder
        if view.string != text && !view.hasMarkedText() {
            view.string = text
            view.needsDisplay = true
            view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
            view.scrollRangeToVisible(view.selectedRange())
        }
        if focusRequest != context.coordinator.lastFocusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            DispatchQueue.main.async { [weak view] in
                if let view { view.window?.makeFirstResponder(view) }
            }
        }
    }
}
