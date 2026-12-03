import AppKit
import PDFKit

struct ReadingPosition: Codable, Equatable {
    let pageIndex: Int
    let horizontalFraction: CGFloat
    let verticalFraction: CGFloat
    let scale: CGFloat?

    init(pageIndex: Int, horizontalFraction: CGFloat, verticalFraction: CGFloat, scale: CGFloat?) {
        self.pageIndex = pageIndex
        self.horizontalFraction = horizontalFraction
        self.verticalFraction = verticalFraction
        self.scale = scale
    }

    @MainActor
    init?(from view: PDFView, scrollView: NSScrollView) {
        guard let document = view.document, document.pageCount > 0 else { return nil }
        let clip = scrollView.contentView
        guard !clip.bounds.isEmpty else { return nil }
        let center = clip.convert(CGPoint(x: clip.bounds.midX, y: clip.bounds.midY), to: view)
        guard let page = view.page(for: center, nearest: true) ?? view.currentPage else { return nil }
        let index = document.index(for: page)
        guard index >= 0, index < document.pageCount else { return nil }
        let bounds = page.bounds(for: view.displayBox)
        guard !bounds.isEmpty else { return nil }
        let anchor = view.convert(center, to: page)
        guard anchor.x.isFinite, anchor.y.isFinite else { return nil }

        pageIndex = index
        horizontalFraction = Self.fraction((anchor.x - bounds.minX) / bounds.width)
        verticalFraction = Self.fraction((anchor.y - bounds.minY) / bounds.height)
        let zoom = view.scaleFactor
        scale = !view.autoScales && zoom.isFinite && zoom > 0 ? zoom : nil
    }

    @MainActor
    func restore(in view: PDFView, scrollView: NSScrollView) -> Bool {
        guard let document = view.document, document.pageCount > 0,
              !view.bounds.isEmpty, !scrollView.contentView.bounds.isEmpty,
              let page = document.page(at: max(0, min(pageIndex, document.pageCount - 1))) else { return false }
        let clip = scrollView.contentView
        let pageBounds = page.bounds(for: view.displayBox)
        guard !pageBounds.isEmpty else { return false }

        if let scale, scale.isFinite, scale > 0 {
            view.autoScales = false
            view.scaleFactor = min(view.maxScaleFactor, max(view.minScaleFactor, scale))
        } else {
            view.autoScales = true
        }
        view.layoutDocumentView()
        view.layoutSubtreeIfNeeded()
        view.go(to: page)

        if pageIndex >= document.pageCount {
            return true
        }

        let point = CGPoint(x: pageBounds.minX + pageBounds.width * Self.fraction(horizontalFraction),
                            y: pageBounds.minY + pageBounds.height * Self.fraction(verticalFraction))
        let anchor = clip.convert(view.convert(point, from: page), from: view)
        guard anchor.x.isFinite, anchor.y.isFinite else { return false }
        let viewport = clip.bounds
        let centered = CGRect(x: anchor.x - viewport.width / 2, y: anchor.y - viewport.height / 2,
                              width: viewport.width, height: viewport.height)
        clip.scroll(to: clip.constrainBoundsRect(centered).origin)
        scrollView.reflectScrolledClipView(clip)
        return true
    }

    private static func fraction(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return 0.5 }
        return (min(1, max(0, value)) * 10_000).rounded() / 10_000
    }
}

@MainActor
final class ReadingPositionTracker {
    private let store: PaperStore
    private weak var document: PDFDocument?
    private weak var view: PDFView?
    private weak var observedClip: NSClipView?
    private var id: UUID?
    private var saved: ReadingPosition?
    private var needsRestoration = false
    private var isRestoring = false
    private var saveTask: Task<Void, Never>?
    private var scrollObserver: NSObjectProtocol?
    private var frameObserver: NSObjectProtocol?
    private var terminationObserver: NSObjectProtocol?

    init(store: PaperStore) {
        self.store = store
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        }
    }

    deinit {
        saveTask?.cancel()
        for observer in [scrollObserver, frameObserver, terminationObserver].compactMap({ $0 }) {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func open(entryID: UUID?, document: PDFDocument, preserving position: ReadingPosition? = nil) -> ReadingPosition? {
        flush()
        stopObserving()
        view = nil
        self.document = document
        id = entryID
        saved = position ?? entryID.flatMap { try? store.readingPosition(for: $0) }
        needsRestoration = entryID != nil || position != nil
        return saved
    }

    func attach(_ view: PDFView) {
        guard id != nil || needsRestoration, let document, view.document === document else { return }
        if self.view !== view {
            flush()
            stopObserving()
            self.view = view
            needsRestoration = true
            view.postsFrameChangedNotifications = true
            frameObserver = observer(for: NSView.frameDidChangeNotification, object: view)
        }
        viewportDidChange(view)
    }

    func detach(_ view: PDFView) {
        guard self.view === view else { return }
        flush()
        stopObserving()
        self.view = nil
    }

    func viewportDidChange(_ view: PDFView) {
        guard self.view === view, let document, view.document === document, !isRestoring,
              let scrollView = view.documentView?.enclosingScrollView else { return }
        observeScrollView(scrollView)

        if needsRestoration {
            isRestoring = true
            if let saved {
                needsRestoration = !saved.restore(in: view, scrollView: scrollView)
            } else if !view.bounds.isEmpty, !scrollView.contentView.bounds.isEmpty,
                      let firstPage = document.page(at: 0) {
                view.go(to: firstPage)
                needsRestoration = false
            }
            isRestoring = false
            return
        }

        guard id != nil else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(250))
                self?.flush()
            } catch { }
        }
    }

    private func observer(for name: Notification.Name, object: NSView) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self, let view = self.view { self.viewportDidChange(view) }
            }
        }
    }

    private func observeScrollView(_ scrollView: NSScrollView) {
        let clip = scrollView.contentView
        guard observedClip !== clip else { return }
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        observedClip = clip
        clip.postsBoundsChangedNotifications = true
        scrollObserver = observer(for: NSView.boundsDidChangeNotification, object: clip)
    }

    private func stopObserving() {
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        if let frameObserver { NotificationCenter.default.removeObserver(frameObserver) }
        scrollObserver = nil
        frameObserver = nil
        observedClip = nil
    }

    private func flush() {
        saveTask?.cancel()
        saveTask = nil
        guard let id, !needsRestoration, !isRestoring, let view, let document, view.document === document,
              let scrollView = view.documentView?.enclosingScrollView,
              let position = ReadingPosition(from: view, scrollView: scrollView), position != saved else { return }
        do {
            try store.saveReadingPosition(position, for: id)
            saved = position
        } catch {
            // A transient write error can be retried on the next viewport change.
        }
    }
}
