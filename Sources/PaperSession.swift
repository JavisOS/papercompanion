import AppKit
import PDFKit

/// Store navigation only. The paper library owns the PDF's location, marks and reading position.
struct PaperSession: Codable {
    var paperID: UUID?
    var readerPanel: String?
    var showsPanel = true
    var project: Project?
    var writingOpen = false
    var writingInFront = false

    static let preference = "restoreLastSession"

    static func load(from store: PaperStore) -> Self {
        let url = store.directory.appendingPathComponent("LastSession.json")
        guard let data = try? Data(contentsOf: url), let session = try? JSONDecoder().decode(Self.self, from: data)
        else { return Self() }
        return session
    }

    func save(to store: PaperStore) throws {
        let url = store.directory.appendingPathComponent("LastSession.json")
        if paperID == nil && project == nil {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            return
        }
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    @MainActor
    func restoreReader(_ model: ReaderModel) {
        guard model.current == nil, model.pendingImport == nil,
              let id = paperID, let entry = model.library.first(where: { $0.id == id }) else { return }
        // The normal library path also checks for moved and replaced files.
        model.openEntry(entry)
        guard model.current?.entryID == id else { return }
        model.panel = readerPanel.flatMap(ReaderPanel.init(rawValue:)) ?? .translation
        model.showPanel = showsPanel
    }

    struct Project: Codable {
        let directory: URL
        let bookmark: Data?
        let main: String
        let mainIdentity: PaperFileState
        let source: String
        let engine: String
        let pane: String
        let preview: ReadingPosition?
        let editor: EditorPosition?

        @MainActor
        init?(_ model: WritingWorkspaceModel, views: WritingViewport) {
            guard let root = model.projectFolder, let file = model.mainFile,
                  let identity = PaperFileState(at: file) else { return nil }
            directory = root
            bookmark = try? root.bookmarkData(options: .withoutImplicitSecurityScope)
            main = model.sourceDisplayName(for: file)
            mainIdentity = identity
            let selected = model.selectedFile ?? file
            source = model.sourceDisplayName(for: selected)
            engine = model.engine.rawValue
            pane = model.pane.rawValue
            preview = views.preview(for: file)
            editor = views.position(for: selected)
        }

        private func file(_ path: String, under root: URL) -> URL? {
            guard !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return nil }
            let result = root.appendingPathComponent(path).standardizedFileURL
            guard result.resolvingSymlinksInPath().path == result.path,
                  WritingProjectItem.supportsEditing(result), PaperFileState(at: result) != nil else { return nil }
            return result
        }

        @MainActor
        func restore(_ model: WritingWorkspaceModel, views: WritingViewport) -> Bool {
            guard model.projectFolder == nil, directory.isFileURL else { return false }
            var stale = false
            let moved = bookmark.flatMap {
                try? URL(resolvingBookmarkData: $0, options: [.withoutUI, .withoutMounting, .withoutImplicitStartAccessing],
                         bookmarkDataIsStale: &stale)
            }
            for candidate in [moved, directory].compactMap({ $0 }) {
                let root = candidate.standardizedFileURL.resolvingSymlinksInPath()
                // Opening a project compiles it. Never silently run a different main file at a reused path.
                guard root.isFileURL, !root.pathComponents.contains(".Trash"),
                      !root.pathComponents.contains(".Trashes"),
                      let file = file(main, under: root), let state = PaperFileState(at: file),
                      mainIdentity.isSameFile(as: state, onSameVolume: moved?.path == root.path) else { continue }
                guard model.openMainFile(file, in: root, restoringEngine: LatexEngine(rawValue: engine)) else { return false }
                if let selected = self.file(source, under: root), selected != file {
                    model.selectSource(selected)
                }
                model.pane = WritingPane(rawValue: pane) ?? .source
                views.prepare(main: file, preview: preview, source: model.selectedFile,
                              editor: model.selectedFile.map(model.sourceDisplayName(for:)) == source ? editor : nil)
                return true
            }
            return false
        }
    }
}

/// The insertion point and the first visible line may be far apart after scrolling.
struct EditorPosition: Codable, Equatable {
    let caret: SourceCursor
    let top: SourceCursor?
    let inset: CGFloat

    @MainActor
    init(_ editor: NSTextView) {
        let text = editor.string as NSString
        caret = SourceCursor(in: text, at: editor.selectedRange().location)
        let visible = editor.visibleRect.intersection(editor.bounds)
        let point = NSPoint(x: editor.textContainerOrigin.x + 1, y: visible.minY + 1)
        if !visible.isEmpty, text.length > 0,
           let y = Self.lineY(in: editor, at: editor.characterIndexForInsertion(at: point)) {
            top = SourceCursor(in: text, at: editor.characterIndexForInsertion(at: point))
            inset = visible.minY - y
        } else {
            top = nil
            inset = 0
        }
    }

    @MainActor
    private static func lineY(in editor: NSTextView, at index: Int) -> CGFloat? {
        guard let layout = editor.layoutManager, index < (editor.string as NSString).length else { return nil }
        let glyph = layout.glyphIndexForCharacter(at: index)
        return layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + editor.textContainerOrigin.y
    }

    @MainActor
    func restore(in editor: NSTextView) {
        let text = editor.string as NSString
        let range = caret.range(in: text)
        editor.setSelectedRange(range)
        guard let top, let scroll = editor.enclosingScrollView,
              let y = Self.lineY(in: editor, at: top.range(in: text).location) else {
            editor.scrollRangeToVisible(range)
            return
        }
        let clip = scroll.contentView
        var bounds = clip.bounds
        bounds.origin.y = y + inset
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
    }
}

/// Keep positions until the matching AppKit views exist, even when compilation takes
/// a while or the source is hidden behind the translation or vocabulary panel.
@MainActor
final class WritingViewport {
    private weak var pdf: PDFView?
    private weak var editor: NSTextView?
    private var main: URL?
    private var source: URL?
    private var savedPDF: ReadingPosition?
    private var savedEditor: EditorPosition?

    func prepare(main: URL, preview: ReadingPosition?, source: URL?, editor: EditorPosition?) {
        self.main = main
        self.source = source
        savedPDF = preview
        savedEditor = editor
    }

    func preview(for file: URL) -> ReadingPosition? {
        guard file == main else { return nil }
        if let pdf, let scroll = pdf.documentView?.enclosingScrollView,
           let position = ReadingPosition(from: pdf, scrollView: scroll) { return position }
        return savedPDF
    }

    func position(for file: URL) -> EditorPosition? {
        guard file == source else { return nil }
        if let editor, !editor.isHidden, !editor.visibleRect.isEmpty { return EditorPosition(editor) }
        return savedEditor
    }

    func attachPDF(_ view: PDFView, file: URL) {
        if file != main { savedPDF = nil }
        main = file
        pdf = view
    }

    func attachEditor(_ view: NSTextView, file: URL) {
        source = file
        editor = view
        savedEditor = nil
    }

    func capture() {
        if let main { savedPDF = preview(for: main) }
        if let source { savedEditor = position(for: source) }
    }
}
