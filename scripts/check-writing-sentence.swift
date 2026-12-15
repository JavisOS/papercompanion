import Foundation
import PDFKit

@main
struct CheckWritingSentence {
    @MainActor
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try fixture.write(to: folder.appendingPathComponent("sample.tex"), atomically: true, encoding: .utf8)
        for _ in 0..<2 {
            let compiler = Process()
            compiler.currentDirectoryURL = folder
            compiler.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
            compiler.environment = ["PATH": path + ":/Library/TeX/texbin"]
            compiler.arguments = ["pdflatex", "-no-shell-escape", "-interaction=nonstopmode", "-halt-on-error", "sample.tex"]
            compiler.standardOutput = FileHandle.nullDevice
            try compiler.run()
            compiler.waitUntilExit()
            precondition(compiler.terminationStatus == 0, "Cannot compile the test PDF with pdflatex")
        }
        let document = PDFDocument(url: folder.appendingPathComponent("sample.pdf"))!
        let page = document.page(at: 0)!
        let raw = page.string! as NSString
        func click(_ text: String, last: Bool = true) -> String {
            let range = raw.range(of: text, options: last ? .backwards : [])
            precondition(range.location != NSNotFound, "Fixture text missing: \(text)")
            let bounds = page.selection(for: range)!.bounds(for: page)
            let point = CGPoint(x: bounds.midX, y: bounds.midY)
            guard let selection = WritingSentence.selection(on: page, at: point) else {
                preconditionFailure("Could not locate \(text)")
            }
            precondition(selection.selectionsByLine().contains { $0.bounds(for: page).contains(point) })
            return selection.string!.replacingOccurrences(of: "-\n", with: "")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        // The same phrase appears in both columns after many synthetic spaces,
        // line numbers, ligatures, inline formulas and references.
        precondition(click("account", last: false) == "Our account covers local costs.")
        for term in ["Our", "account", "new", "pretation"] {
            let result = click(term)
            precondition(result == "Our account offers a new interpretation.", "Unexpected sentence: \(result)")
        }
        precondition(click("cycles") == "Few problems among the cycles are more informative than other results.")
        precondition(click("topic") == "Each topic deserves further investigation.")
        let math = click("exceeds")
        precondition(math.hasPrefix("An issue occurs when") && math.contains("κ") && math.hasSuffix("(Section 1)."))
        precondition(click("difficult") == "The staff file is difficult to classify.")
        precondition(click("expenses") == "Several expenses are still unknown.")
        precondition(click("efficient") == "This efficient firm filed the first office visit.")
        precondition(WritingSentence.selection(on: page, at: CGPoint(x: 10, y: 10)) == nil)
        print("Writing PDF sentence selection checks passed")
    }

    private static let fixture = #"""
    \documentclass[twocolumn]{article}
    \setlength{\textwidth}{460pt}
    \setlength{\columnsep}{16pt}
    \begin{document}
    \newcount\linenum
    \linenum=1
    \setbox1=\vbox{\loop \hbox{\small\the\linenum} \advance\linenum by 1\ifnum\linenum<44\repeat}
    \noindent\llap{\smash{\raise 9pt\hbox{\lower\ht1\copy1\hskip18pt}}}
    This efficient firm filed the first office visit. Offices find the difference between two offices.
    If $v=d/(\kappa+s)$, this term changes in time (Section~\ref{sec:a}).
    A fluent workflow requires a first order approximation of $\kappa$.
    \section{Methods}\label{sec:a}
    Several expenses are still unknown. Our account covers local costs. This next sentence follows.
    \newpage
    A missing sentence is followed by one more (Doe et al., 2001). Missing evidence leads to an additional problem for this article.
    An issue occurs when $v=d/(\kappa+s)$ exceeds the prior $\kappa$ and the posterior $\gamma$ (Section~\ref{sec:a}).

    Few problems among the cycles are more informative than other results. Our account offers a new inter-\\pretation.
    Each topic deserves further investigation. The staff file is difficult to classify.
    \end{document}
    """#
}
