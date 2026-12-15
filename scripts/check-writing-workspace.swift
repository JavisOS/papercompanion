import Foundation
import PDFKit

// Compile this check with the writing sources only. Never open the user's library.
struct PaperStore {
    let directory: URL
    static func appStore() -> Self { fatalError("Writing checks must inject a temporary history directory.") }
}

@main
@MainActor
struct CheckWritingWorkspace {
    static func main() async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("paper-writing-\(UUID())", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: root) }
        let project = root.resolvingSymlinksInPath().appendingPathComponent("Two chapters", isDirectory: true)
        let chapters = project.appendingPathComponent("sections", isDirectory: true)
        try manager.createDirectory(at: chapters, withIntermediateDirectories: true)
        let main = project.appendingPathComponent("main.tex")
        let intro = chapters.appendingPathComponent("intro.tex")
        let results = chapters.appendingPathComponent("results.tex")
        let preamble = #"""
        \documentclass{article}
        \setlength{\textwidth}{196pt}
        \begin{document}
        \raggedright
        \input{sections/intro}
        \newpage
        \input{sections/results}
        \end{document}
        """#
        let passage = "We compare two models on a task with three\nseparate data sets and measure how often they agree."
        let source = "\\noindent\n\(passage)\n\nSame claim. Same claim.\n\nValues $x+y$ are reported.\n\n"
        let other = "These results support the claim.\n\n"
        try preamble.write(to: main, atomically: true, encoding: .utf8)
        try source.write(to: intro, atomically: true, encoding: .utf8)
        try other.write(to: results, atomically: true, encoding: .utf8)
        let history = WritingHistoryStore(directory: root.appendingPathComponent("history", isDirectory: true))
        let model = WritingWorkspaceModel(history: history)
        precondition(model.openProject(project))
        try await wait { !model.isBuilding }
        precondition(model.document?.pageCount == 2 && model.selectedFile == main, model.buildLog)
        let page = model.document!.page(at: 0)!
        let text = page.string! as NSString
        let first = text.range(of: "We compare")
        let last = text.range(of: "agree.")
        precondition(first.location != NSNotFound && last.location != NSNotFound, text as String)
        let pdf = page.selection(for: NSUnionRange(first, last))!
        let lines = pdf.selectionsByLine()
        precondition(lines.count > 1)
        let start = location(lines.first!, page: page, number: 1)
        let end = location(lines.last!, page: page, number: 1)
        let nextPage = model.document!.page(at: 1)!
        let next = location(nextPage.selection(for: (nextPage.string! as NSString).range(of: "results"))!,
                            page: nextPage, number: 2)
        func jump(_ at: LatexPDFLocation, selected: String? = nil, end: LatexPDFLocation? = nil) async throws {
            let previous = model.sourceJump?.id
            model.jumpFromPDF(pageNumber: at.page, x: at.x, y: at.y, selectedText: selected, end: end)
            try await wait { model.sourceJump?.id != previous || model.errorMessage != nil }
            precondition(model.errorMessage == nil, model.errorMessage ?? "")
        }
        try await jump(start, selected: pdf.string!, end: end)
        let expected = (source as NSString).range(of: passage)
        precondition(model.selectedFile == intro && model.sourceJump?.followsPDFSelection == true)
        precondition(model.sourceJump?.selection == expected && model.writingTarget?.original == passage, model.status)
        let initial = model.writingTarget!
        precondition(initial.file == intro && initial.line == 2 && initial.column == 1)

        // Even a valid match must be rejected if the PDF selection ends in another file.
        try await jump(start, selected: pdf.string!, end: next)
        precondition(model.writingTarget == nil && model.sourceJump?.selection == nil)
        try await jump(next)
        precondition(model.selectedFile == results && model.writingTarget == nil)
        let repeated = page.selection(for: text.range(of: "Same claim."))!
        let ambiguous = location(repeated, page: page, number: 1)
        try await jump(ambiguous, selected: repeated.string!, end: ambiguous)
        precondition(model.selectedFile == intro && model.sourceJump?.selection == nil && model.writingTarget == nil)

        model.selectForWriting(file: intro, range: (source as NSString).range(of: "$x+y$"))
        precondition(model.writingTarget == nil)
        model.selectForWriting(file: intro, range: NSRange(location: expected.location, length: 0))
        let cursor = model.writingTarget!
        precondition(!cursor.replacesText && cursor.original.isEmpty)
        precondition(cursor.replacement(for: "First, we establish a baseline.", in: source) == "First, we establish a baseline. ")
        let escaped = cursor.replacement(for: #"  50% & $10 #a_b {c} \input ~ ^  "#, in: source)
        precondition(escaped == ##"50\% \& \$10 \#a\_b \{c\} \textbackslash{}input \textasciitilde{} \textasciicircum{}"##)
        model.selectForWriting(file: intro, range: (source as NSString).range(of: "x+y"))
        precondition(model.writingTarget == nil)
        model.selectForWriting(file: intro, range: expected)
        precondition(model.writingTarget == initial)
        let detached = WritingEditorConnection()
        // A valid target reaches the disconnected editor. Stale or invalid targets must fail earlier.
        func rejection(_ target: WritingTarget, _ english: String = "Revised claim.") throws -> String {
            do {
                try model.applyEnglish(english, to: target, editor: detached)
                preconditionFailure("A detached editor cannot accept a replacement.")
            } catch let error as WritingEditError { return error.message }
        }
        let editorError = try rejection(initial)
        let staleError = try rejection(cursor)
        let unchangedError = try rejection(initial, passage)
        precondition(staleError != editorError && unchangedError != editorError)
        let external = source + "% External edit\n"
        try external.write(to: intro, atomically: true, encoding: .utf8)
        let diskError = try rejection(initial)
        precondition(diskError == staleError)
        let preserved = try String(contentsOf: intro, encoding: .utf8)
        precondition(preserved == external)
        model.jumpFromPDF(pageNumber: 1, x: start.x, y: start.y, selectedText: pdf.string, end: end)
        try await wait { model.errorMessage != nil }
        precondition(model.writingTarget == nil && model.sourceText == source)

        try source.write(to: intro, atomically: true, encoding: .utf8)
        model.selectForWriting(file: intro, range: expected)
        model.editSource(source + "New evidence.\n\n")
        precondition(model.writingTarget == nil && !model.hasUnsavedChanges)
        model.jumpFromPDF(pageNumber: 1, x: start.x, y: start.y, selectedText: pdf.string, end: end)
        precondition(model.writingHint != nil && model.writingTarget == nil)
        model.selectForWriting(file: intro, range: expected)
        let revisionError = try rejection(initial)
        precondition(model.writingTarget?.original == passage && revisionError == staleError)
        model.selectSource(main)
        precondition(model.writingTarget == nil)
        model.buildNow()
        try await wait { !model.isBuilding }
        precondition(model.document?.page(at: 0)?.string?.contains("New evidence.") == true, model.buildLog)
        let untouchedMain = try String(contentsOf: main, encoding: .utf8)
        let untouchedSibling = try String(contentsOf: results, encoding: .utf8)
        precondition(untouchedMain == preamble && untouchedSibling == other)
        print("Writing workspace checks passed.")
    }

    private static func location(_ selection: PDFSelection, page: PDFPage, number: Int) -> LatexPDFLocation {
        let bounds = selection.bounds(for: page)
        let media = page.pageRef?.getBoxRect(.mediaBox) ?? page.bounds(for: .mediaBox)
        return LatexPDFLocation(page: number, x: bounds.midX - media.minX, y: media.maxY - bounds.midY)
    }

    private static func wait(until done: () -> Bool, line: Int = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(40))
        while !done() {
            precondition(ContinuousClock.now < deadline, "Timed out at line \(line).")
            try await Task.sleep(for: .milliseconds(30))
        }
    }
}
