import AppKit
import SwiftUI

struct ExplanationComposerEditor: NSViewRepresentable {
    @Binding var text: String
    let send: () -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true

        let editor = ExplanationQuestionTextView(frame: scrollView.contentView.bounds)
        editor.drawsBackground = false
        editor.isRichText = false
        editor.allowsUndo = true
        editor.font = .systemFont(ofSize: NSFont.systemFontSize)
        editor.isVerticallyResizable = true
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.textContainerInset = NSSize(width: 9, height: 8)
        editor.textContainer?.lineFragmentPadding = 0
        editor.setAccessibilityLabel("问题")
        editor.setAccessibilityHelp("回车发送，Shift + 回车换行。")
        scrollView.documentView = editor
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let editor = scrollView.documentView as? ExplanationQuestionTextView else { return }
        let draft = $text
        editor.onChange = { value in
            if draft.wrappedValue != value { draft.wrappedValue = value }
        }
        editor.onSend = send

        guard !editor.hasMarkedText(), editor.string != text else { return }
        editor.undoManager?.removeAllActions(withTarget: editor)
        editor.string = text
        let start = NSRange(location: 0, length: 0)
        editor.setSelectedRange(start)
        editor.scrollRangeToVisible(start)
        editor.needsDisplay = true
    }
}

final class ExplanationQuestionTextView: NSTextView {
    var onChange: ((String) -> Void)?
    var onSend: (() -> Void)?

    private var settingMarkedText = false

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText() else { return }
        ("输入你想问的问题…" as NSString).draw(at: textContainerOrigin, withAttributes: [
            .font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: NSColor.placeholderTextColor
        ])
    }

    override func didChangeText() {
        super.didChangeText()
        reportCommittedText()
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        settingMarkedText = true
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        settingMarkedText = false
        needsDisplay = true
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        reportCommittedText()
    }

    override func unmarkText() {
        super.unmarkText()
        reportCommittedText()
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        // Let the input method commit or dismiss its candidate before interpreting shortcuts.
        guard !hasMarkedText(), event.keyCode == 36 || event.keyCode == 76 else {
            super.keyDown(with: event)
            reportCommittedText()
            return
        }
        switch modifiers {
        case [], .command:
            if !event.isARepeat { onSend?() }
        case .shift:
            insertNewline(nil)
        default:
            super.keyDown(with: event)
        }
    }

    private func reportCommittedText() {
        needsDisplay = true
        if !settingMarkedText, !hasMarkedText() { onChange?(string) }
    }
}
