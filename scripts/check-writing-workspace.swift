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
        let mixed = #"We divide $x$ by $y$ to obtain the ratio $r=x/y$."#
        let source = "\\noindent\n\(passage)\n\nSame claim. Same claim.\n\nValues $x+y$ are reported.\n\n\(mixed)\n\n"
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
        model.selectForWriting(file: intro, range: (source as NSString).range(of: "\n\n"))
        precondition(model.writingTarget == nil)
        let mixedStart = text.range(of: "We divide").location
        let mixedEnd = text.range(of: ".", range: NSRange(location: mixedStart, length: text.length - mixedStart))
        let mixedPDF = page.selection(for: NSRange(location: mixedStart, length: NSMaxRange(mixedEnd) - mixedStart))!
        let rows = mixedPDF.selectionsByLine()
        try await jump(location(rows.first!, page: page, number: 1), selected: mixedPDF.string!,
                       end: location(rows.last!, page: page, number: 1))
        let protected = model.writingTarget!
        precondition(protected.original == mixed && protected.fragments == ["$x$", "$y$", "$r=x/y$"])
        precondition(protected.template == "We divide [[1]] by [[2]] to obtain the ratio [[3]].")
        precondition(protected.replacement(for: protected.template, in: source) == mixed)
        let revised = #"The ratio [[3]] divides [[1]] by [[2]] with 5% error. \input{file}"#
        precondition(protected.replacement(for: revised, in: source)
                     == #"The ratio $r=x/y$ divides $x$ by $y$ with 5\% error. \textbackslash{}input\{file\}"#)
        for invalid in ["Forgot all math.", "Unknown [[1]] [[2]] [[4]].", "Missing [[1]] [[2]].",
                        "Duplicate [[1]] [[2]] [[2]] [[3]].", "[[1]] [[2]] [[3]]", "Malformed [[1]] [[2]] [[3]] [[."] {
            precondition(protected.markerProblem(in: invalid) != nil && protected.replacement(for: invalid, in: source).isEmpty)
        }
        let linked = #"We refer to the sample in Section~\ref{sec:sample} with a 5\% margin."#
        let ref = WritingTarget(session: UUID(), revision: 1, file: intro, text: linked,
                                range: NSRange(location: 0, length: linked.utf16.count))!
        precondition(ref.replacement(for: ref.template, in: linked) == linked)
        for enclosingSource in ["% \(mixed)", "\\label{\(mixed)}", "\\begin{equation}\(mixed)\\end{equation}"] {
            precondition(WritingTarget(session: UUID(), revision: 1, file: intro, text: enclosingSource,
                                       range: (enclosingSource as NSString).range(of: mixed)) == nil)
        }
        model.selectForWriting(file: intro, range: NSRange(location: expected.location, length: 0))
        let cursor = model.writingTarget!
        precondition(!cursor.replacesText && cursor.original.isEmpty)
        precondition(cursor.replacement(for: "First, we establish a baseline.", in: source) == "First, we establish a baseline. ")
        precondition(cursor.replacement(for: "Old marker [[1]].", in: source).isEmpty)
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
        try await wait { model.sourceText == external && !model.isBuilding }
        precondition(model.writingTarget == nil && model.errorMessage == nil)
        try await jump(start, selected: pdf.string!, end: end)
        precondition(model.writingTarget?.original == passage)

        try source.write(to: intro, atomically: true, encoding: .utf8)
        model.refreshFromDisk(refreshTree: true)
        try await wait { !model.isBuilding }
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
        let changedSibling = other + "% Edited outside the workspace.\n"
        try changedSibling.write(to: results, atomically: true, encoding: .utf8)
        model.selectSource(results)
        model.selectSource(main)
        try await wait { !model.isBuilding }
        try await jump(next, selected: other.trimmingCharacters(in: .whitespacesAndNewlines))
        precondition(model.sourceText == changedSibling && model.writingTarget != nil)

        // A Finder replacement can have the exact same timestamp and size.
        let stamp = try manager.attributesOfItem(atPath: results.path)[.modificationDate] as! Date
        let revisedResults = changedSibling.replacingOccurrences(of: "support", with: "confirm")
        try revisedResults.write(to: results, atomically: true, encoding: .utf8)
        try manager.setAttributes([.modificationDate: stamp], ofItemAtPath: results.path)
        model.buildNow()
        try await wait { !model.isBuilding }
        precondition(model.sourceText == revisedResults && model.writingTarget == nil)
        precondition(model.document?.page(at: 1)?.string?.contains("confirm") == true, model.buildLog)
        try await jump(next, selected: "These results confirm the claim.")
        precondition(model.writingTarget?.original == "These results confirm the claim.")
        model.jumpFromSource(line: 1, column: 8)
        try await wait { model.pdfJump != nil || model.errorMessage != nil }
        precondition(model.pdfJump?.location.page == 2)

        // A second replacement between build request and delivery must win,
        // even when the subfile is not the currently displayed editor.
        model.selectSource(main)
        model.buildNow()
        try other.write(to: results, atomically: true, encoding: .utf8)
        try await wait { !model.isBuilding }
        precondition(model.document?.page(at: 1)?.string?.contains("support") == true)
        try await jump(next)
        precondition(model.sourceText == other)

        let incoming = root.appendingPathComponent("results.tex")
        let figure = root.appendingPathComponent("figure.dat")
        let newFigure = chapters.appendingPathComponent("figure.dat")
        try revisedResults.write(to: incoming, atomically: true, encoding: .utf8)
        try Data([0, 255, 0]).write(to: figure)
        let plan = try model.prepareImport([incoming, figure], into: chapters)
        precondition(plan.replacements == [results])
        do {
            try await model.importFiles(plan)
            preconditionFailure("Unconfirmed overwrite")
        } catch is WorkspaceError {}
        precondition(!manager.fileExists(atPath: newFigure.path))
        try await model.importFiles(plan, replacing: true)
        try await wait { !model.isBuilding }
        let backup = try history.snapshot(for: project, version: model.historyVersions.first!.id)
        precondition(backup["sections/results.tex"] == Data(other.utf8))
        precondition(manager.contentsEqual(atPath: figure.path, andPath: newFigure.path))
        precondition(manager.contentsEqual(atPath: incoming.path, andPath: results.path))
        precondition(model.mainFile == main && model.selectedFile == results && model.sourceText == revisedResults)
        try await jump(next)
        precondition(model.selectedFile == results && model.sourceText == revisedResults)
        let addition = root.appendingPathComponent("extra.tex")
        try source.write(to: addition, atomically: true, encoding: .utf8)
        try await model.importFiles(model.prepareImport([addition], into: project))
        try await wait { !model.isBuilding }
        precondition(model.sourceFiles.contains(project.appendingPathComponent("extra.tex")))
        let link = project.appendingPathComponent("linked", isDirectory: true)
        try manager.createSymbolicLink(at: link, withDestinationURL: root)
        for (files, target) in [([incoming], root), ([incoming], link), ([results], chapters),
                                ([project], chapters), ([figure, figure], project)] {
            do {
                _ = try model.prepareImport(files, into: target)
                preconditionFailure("Unsafe or ambiguous destination")
            } catch is WorkspaceError {}
        }
        let stale = try model.prepareImport([incoming], into: chapters)
        try other.write(to: results, atomically: true, encoding: .utf8)
        do {
            try await model.importFiles(stale, replacing: true)
            preconditionFailure("Changed after confirmation")
        } catch is WorkspaceError {}
        let draft = revisedResults + "% Local edit\n"
        model.editSource(draft)
        model.refreshFromDisk(refreshTree: true)
        model.buildNow()
        precondition(model.hasUnsavedChanges && model.sourceText == draft && !model.isBuilding)
        let onDisk = try String(contentsOf: results, encoding: .utf8)
        precondition(onDisk == other)
        do {
            _ = try model.prepareImport([incoming], into: chapters)
            preconditionFailure("Unsaved editor")
        } catch is WorkspaceError {}
        model.reloadSelectedSource(discardChanges: true)
        try await wait { !model.isBuilding }
        try await jump(next)
        precondition(model.sourceText == other && !model.hasUnsavedChanges)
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
