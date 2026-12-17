import AppKit
import PDFKit

@main
@MainActor
struct CheckSession {
    static func main() async throws {
        _ = NSApplication.shared
        let manager = FileManager.default
        let root = URL.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("paper-resume-" + UUID().uuidString, isDirectory: true)
        let store = PaperStore(directory: root.appendingPathComponent("storage", isDirectory: true))
        let project = root.appendingPathComponent("paper", isDirectory: true)
        let chapters = project.appendingPathComponent("chapters", isDirectory: true)
        try manager.createDirectory(at: chapters, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let main = chapters.appendingPathComponent("draft.tex")
        let part = chapters.appendingPathComponent("part.tex")
        let tex = "\\documentclass{article}\n\\begin{document}\nPage one.\n\\newpage\n\\input{part}\n\\end{document}"
        try tex.write(to: main, atomically: true, encoding: .utf8)
        let body = String(repeating: "% An editor navigation test\n", count: 80) + "Second page."
        try body.write(to: part, atomically: true, encoding: .utf8)
        let history = WritingHistoryStore(directory: root.appendingPathComponent("versions", isDirectory: true))
        let model = WritingWorkspaceModel(history: history)
        precondition(model.openMainFile(main, in: project))
        model.selectSource(part)
        model.pane = .writing
        let views = WritingViewport()
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 420, height: 160)
        let editor = scroll.documentView as! NSTextView
        editor.string = body
        editor.setSelectedRange(SourceCursor(line: 15, column: 4).range(in: body as NSString))
        editor.layoutManager!.ensureLayout(for: editor.textContainer!)
        scroll.layoutSubtreeIfNeeded()
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 650))
        views.attachEditor(editor, file: part)
        let cursor = EditorPosition(editor)
        precondition(cursor.caret == SourceCursor(line: 15, column: 4) && (cursor.top?.line ?? 0) > 20)
        views.capture()
        editor.isHidden = true
        for _ in 0..<300 where model.isBuilding { try await Task.sleep(for: .milliseconds(50)) }
        guard let doc = model.document, doc.pageCount == 2 else { fatalError(model.buildLog) }
        let pdf = PDFView(frame: NSRect(x: 0, y: 0, width: 430, height: 340))
        pdf.displayMode = .singlePageContinuous
        pdf.document = doc
        pdf.layoutDocumentView()
        let point = ReadingPosition(pageIndex: 1, horizontalFraction: 0.5, verticalFraction: 0.63, scale: 1.42)
        precondition(point.restore(in: pdf, scrollView: pdf.documentView!.enclosingScrollView!))
        views.attachPDF(pdf, file: main)
        precondition(views.preview(for: main)?.pageIndex == 1)
        let original = root.appendingPathComponent("reading.pdf")
        precondition(doc.write(to: original))
        let reader = ReaderModel(store: store)
        reader.importPaper(original, choice: .library)
        let id = reader.current!.entryID!
        try store.saveReadingPosition(point, for: id)
        var session = PaperSession(paperID: id, readerPanel: ReaderPanel.notes.rawValue, showsPanel: false,
                                   project: PaperSession.Project(model, views: views), writingOpen: true, writingInFront: true)
        try session.save(to: store)
        let saved = PaperSession.load(from: store)
        let resumed = ReaderModel(store: store)
        saved.restoreReader(resumed)
        precondition(resumed.current?.entryID == id && resumed.pageNumber == 2 && resumed.panel == .notes && !resumed.showPanel)
        let other = ReaderModel(store: store)
        other.requestImport(original)
        saved.restoreReader(other)
        precondition(other.current == nil && other.pendingImport != nil)
        let fresh = WritingWorkspaceModel(history: history)
        let positions = WritingViewport()
        precondition(saved.project!.restore(fresh, views: positions))
        precondition(fresh.mainFile == main && fresh.selectedFile == part && fresh.pane == .writing)
        precondition(fresh.sourceText == body && fresh.writingTarget == nil && !fresh.hasUnsavedChanges)
        precondition(positions.preview(for: main)?.pageIndex == 1 && positions.preview(for: part) == nil)
        precondition(positions.position(for: part) == cursor && positions.position(for: main) == nil)
        editor.isHidden = false
        scroll.contentView.scroll(to: .zero)
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        cursor.restore(in: editor)
        precondition(EditorPosition(editor).caret == cursor.caret && EditorPosition(editor).top == cursor.top)
        editor.string = "Short."
        cursor.restore(in: editor)
        precondition(editor.selectedRange().location <= 6)
        for _ in 0..<300 where fresh.isBuilding { try await Task.sleep(for: .milliseconds(50)) }
        precondition(fresh.document?.pageCount == 2)
        let moved = root.appendingPathComponent("renamed", isDirectory: true)
        try manager.moveItem(at: project, to: moved)
        let missingSource = WritingWorkspaceModel(history: history)
        try manager.removeItem(at: moved.appendingPathComponent("chapters/part.tex"))
        precondition(saved.project!.restore(missingSource, views: WritingViewport()))
        precondition(missingSource.mainFile == missingSource.selectedFile && missingSource.projectFolder == moved)
        for _ in 0..<300 where missingSource.isBuilding { try await Task.sleep(for: .milliseconds(50)) }
        let changed = moved.appendingPathComponent("chapters/draft.tex")
        try manager.moveItem(at: changed, to: root.appendingPathComponent("old.tex"))
        try tex.write(to: changed, atomically: true, encoding: .utf8)
        let different = WritingWorkspaceModel(history: history)
        precondition(!saved.project!.restore(different, views: WritingViewport()) && different.projectFolder == nil)
        reader.importPaper(original, choice: .temporary)
        session = PaperSession(paperID: reader.current?.entryID)
        try session.save(to: store)
        precondition(PaperSession.load(from: store).paperID == nil)
        try Data("broken".utf8).write(to: store.directory.appendingPathComponent("LastSession.json"))
        precondition(PaperSession.load(from: store).project == nil)
        print("Session restoration checks passed.")
    }
}
