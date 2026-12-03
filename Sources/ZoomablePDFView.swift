import AppKit
import PDFKit

final class ZoomablePDFView: PDFView {
    private var scrollMonitor: Any?

    override var document: PDFDocument? {
        get { super.document }
        set {
            // PDFKit resets custom scale bounds when a document is installed.
            let minimum = minScaleFactor
            let maximum = maxScaleFactor
            super.document = newValue
            minScaleFactor = minimum
            maxScaleFactor = maximum
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let scrollMonitor {
            NSEvent.removeMonitor(scrollMonitor)
            self.scrollMonitor = nil
        }
        guard window != nil else { return }

        // PDFKit's nested scroll view receives wheel events before the outer PDF view.
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, event.window === self.window,
                  event.modifierFlags.contains(.option),
                  event.modifierFlags.intersection([.command, .control]).isEmpty,
                  self.document != nil else { return event }
            let point = self.convert(event.locationInWindow, from: nil)
            let delta = event.scrollingDeltaY
            guard self.visibleRect.contains(point), delta.isFinite, delta != 0,
                  abs(delta) >= abs(event.scrollingDeltaX) else { return event }
            if event.momentumPhase.isEmpty {
                self.scrollZoom(delta: delta, precise: event.hasPreciseScrollingDeltas, around: point)
            }
            return nil
        }
    }

    deinit {
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
    }

    private func scrollZoom(delta: CGFloat, precise: Bool, around point: NSPoint) {
        let step = delta * (precise ? 0.004 : 0.115)
        let factor = exp(max(-0.35, min(0.35, step)))
        let next = max(minScaleFactor, min(maxScaleFactor, scaleFactor * factor))
        guard next.isFinite, next != scaleFactor else { return }

        let anchorPage = page(for: point, nearest: true)
        let pagePoint = anchorPage.map { convert(point, to: $0) }
        autoScales = false
        scaleFactor = next
        layoutDocumentView()

        guard let anchorPage, let pagePoint, let scroll = documentView?.enclosingScrollView else { return }
        let clip = scroll.contentView
        let pointer = clip.convert(point, from: self)
        let anchor = clip.convert(convert(pagePoint, from: anchorPage), from: self)
        var bounds = clip.bounds
        bounds.origin.x += anchor.x - pointer.x
        bounds.origin.y += anchor.y - pointer.y
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
    }
}
