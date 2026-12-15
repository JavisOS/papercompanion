import AppKit
import PDFKit
import NaturalLanguage

/// Only follow PDF selections when the source editor is visible. A plain click
/// expands to a sentence exclusively in 中译英; other tabs keep PDFKit's gestures.
@MainActor
final class WritingPDFLink {
    private weak var model: WritingWorkspaceModel?
    private var monitor: Any?
    private var pending: Task<Void, Never>?
    private var follow = false
    private var sentences = false

    deinit {
        pending?.cancel()
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    func configure(follow: Bool, sentences: Bool, view: PDFView) {
        let resume = follow && !self.follow
        self.follow = follow
        self.sentences = sentences
        if !follow { pending?.cancel() }
        if resume, sentences, view.currentSelection != nil { selectionChanged(view) }
    }

    func observe(_ view: PDFView, model: WritingWorkspaceModel?) {
        self.model = model
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self, weak view] event in
            guard let self, let view, self.follow, event.window === view.window,
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return event }
            let point = view.convert(event.locationInWindow, from: nil)
            guard view.visibleRect.contains(point), let page = view.page(for: point, nearest: false),
                  view.window?.attachedSheet == nil else { return event }
            view.highlightedSelections = nil
            self.pending?.cancel()
            self.model?.cancelWritingLocation("请点击正文或拖选要修改的文字。")
            if self.sentences, event.clickCount == 1 {
                let coordinate = view.convert(point, to: page)
                self.pending = Task { [weak self, weak view] in
                    guard await Self.finishedGesture(), let self, let view, self.sentences,
                          view.document === page.document else { return }
                    if let selection = view.currentSelection, !(selection.string ?? "").isEmpty {
                        self.locate(selection, in: view)
                    } else {
                        self.selectSentence(in: view, page: page, point: coordinate)
                    }
                }
            }
            return event
        }
    }

    private static func finishedGesture() async -> Bool {
        do {
            // Wait for PDFKit's tracking loop, including a drag across several lines.
            repeat { try await Task.sleep(for: .milliseconds(110)) }
            while NSEvent.pressedMouseButtons & 1 != 0
            return !Task.isCancelled
        } catch { return false }
    }

    func selectionChanged(_ view: PDFView) {
        guard follow, let document = view.document, document === model?.document,
              let selection = view.currentSelection, !(selection.string ?? "").isEmpty else { return }
        pending?.cancel()
        pending = Task { [weak self, weak view] in
            guard await Self.finishedGesture(), let self, let view, self.follow,
                  view.document === document, let current = view.currentSelection else { return }
            self.locate(current, in: view)
        }
    }

    func handleControlClick(_ view: PDFView, page: PDFPage, point: CGPoint) -> Bool {
        pending?.cancel()
        view.highlightedSelections = nil
        guard sentences else { return false }
        view.clearSelection()
        selectSentence(in: view, page: page, point: point)
        return true
    }

    private func selectSentence(in view: PDFView, page: PDFPage, point: CGPoint) {
        let index = page.characterIndex(at: point)
        guard index >= 0, index < page.numberOfCharacters, let raw = page.string,
              page.characterBounds(at: index).insetBy(dx: -3, dy: -3).contains(point),
              let range = Self.sentence(in: raw, at: index), NSMaxRange(range) <= page.numberOfCharacters,
              let selection = page.selection(for: range) else {
            model?.cancelWritingLocation("请点击正文或拖选要修改的文字。")
            return
        }
        selection.color = NSColor.systemBlue.withAlphaComponent(0.25)
        view.highlightedSelections = [selection]
        locate(selection, in: view)
    }

    static func sentence(in text: String, at index: Int) -> NSRange? {
        // PDFKit emits a newline at every physical line. Keep the UTF-16 offsets
        // intact while asking the tokenizer to find a linguistic sentence.
        let joined = text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        guard index >= 0, index < joined.utf16.count else { return nil }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.setLanguage(.english)
        tokenizer.string = joined
        let span = tokenizer.tokenRange(at: String.Index(utf16Offset: index, in: joined))
        let range = NSRange(span, in: joined)
        guard range.length > 0, NSLocationInRange(index, range) else { return nil }
        return range
    }

    private func locate(_ selection: PDFSelection, in view: PDFView) {
        guard let document = view.document, document === model?.document else { return }
        func anchor(_ row: PDFSelection) -> LatexPDFLocation? {
            guard let page = row.pages.first, page.document === document else { return nil }
            let index = document.index(for: page)
            let media = page.pageRef?.getBoxRect(.mediaBox) ?? page.bounds(for: .mediaBox)
            let box = row.bounds(for: page)
            guard !box.isEmpty, !box.isInfinite, (0..<document.pageCount).contains(index) else { return nil }
            return LatexPDFLocation(page: index + 1, x: box.midX - media.minX, y: media.maxY - box.midY)
        }
        let lines = selection.selectionsByLine().filter { $0.string?.contains(where: { !$0.isWhitespace }) == true }
        guard let text = selection.string, let first = lines.first.flatMap(anchor), let last = lines.last.flatMap(anchor) else {
            model?.cancelWritingLocation("未能定位选区，请直接在源码中选择。")
            return
        }
        model?.jumpFromPDF(pageNumber: first.page, x: first.x, y: first.y,
                           selectedText: text, end: lines.count > 1 ? last : nil)
    }
}
