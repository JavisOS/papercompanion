import Foundation

@main
struct CheckWritingPassage {
    static func main() {
        func check(_ pdf: String, _ source: String, line: Int = 1, _ expected: String? = nil,
                   at testLine: Int = #line) {
            let range = WritingPassage.match(pdf, in: source, nearLine: line)
            let expectedRange = expected.map { (source as NSString).range(of: $0) }
            precondition(range == expectedRange,
                         "Check at line \(testLine) failed for \(pdf): \(String(describing: range))")
        }

        check("  The result is robust. \n", "🐾 前言\r\nThe result is robust. Another sentence.", line: 2,
              "The result is robust.")
        check("Our approach improves recall", "Our  approach \r\n  improves\trecall.", line: 2,
              "Our  approach \r\n  improves\trecall")
        check("The ofﬁce re-\ntrieval task.", "The office retrieval task.", line: 1, "The office retrieval task.")
        check("A well-\nknown model", "A well-known model", line: 1, "A well-known model")
        check("We re\u{00ad}view it.", "We review it.", line: 1, "We review it.")
        let punctuation = "The model’s “inference” cost—unlike training—is low."
        let latex = "The model's \u{60}\u{60}inference'' cost---unlike training---is low."
        check(punctuation, latex, line: 1, latex)
        check("Section title", #"\section{Section title}"#, line: 1, "Section title")
        check("F1 improves by 5%.", #"F1 improves by 5\%."#, line: 1, #"F1 improves by 5\%."#)
        check("A & B", #"A \& B"#, line: 1, #"A \& B"#)
        check("A & B", "A & B")
        check("F1 improves by 5%.", "F1 improves by 5%.")
        for protected in [#"\cite{word}"#, #"\label{word}"#, "$word$", #"\begin{equation}word\end{equation}"#] {
            let range = (protected as NSString).range(of: "word")
            precondition(!WritingPassage.isProse(range, in: protected, manual: true))
            precondition(!WritingPassage.isProse(NSRange(location: range.location, length: 0), in: protected, manual: true))
        }
        check("Key result", #"\begin{document}\textbf{\emph{Key result}}.\end{document}"#, line: 1, "Key result")
        check("Next sentence", "\\% \\$ \\{ % $$\n$x$ and \\(y\\) \\[a\\] Next sentence.", line: 2, "Next sentence")
        check("More evidence", "First sentence.\nMore evidence.\nFinal paragraph.", line: 3, "More evidence")
        check("More evidence", "First sentence.\nMore evidence.\nFinal paragraph.", line: 1, "More evidence")

        for protected in [
            "% Hidden text", #"\cite{Hidden text}"#, #"\ref{Hidden text}"#, #"\label{Hidden text}"#,
            #"\custom{Hidden text}"#, #"\cite[Hidden text]{key}"#, #"\verb|Hidden text|"#,
            "$Hidden text$", "$$Hidden text$$", #"\(Hidden text\)"#, #"\[Hidden text\]"#,
            #"\begin{equation*}\text{Hidden text}\end{equation*}"#,
            #"\begin{verbatim}Hidden text\end{verbatim}"#, #"\newcommand{\name}{\emph{Hidden text}}"#
        ] { check("Hidden text", protected) }
        check("one citation", #"one \cite{citation}"#)
        check("our approach", #"our \textit{approach}"#)
        check("our approach", "our % note\napproach")
        check("our approach", #"our $x$ approach"#)
        check("citation", #"\citation"#)
        check("section", #"\section{End}"#)
        check("model", "models")
        check("value", "prevalue")
        check("same target", "same target\nsame target", line: 2)
        let repeatedVariable = "We measure k distances in this trial."
        let typesetVariable = "We measure $k$ distances in this trial."
        check(repeatedVariable, typesetVariable, typesetVariable)
        check(repeatedVariable, repeatedVariable + "\n" + typesetVariable)
        check(repeatedVariable, typesetVariable + "\n" + repeatedVariable)
        check("very very", "very very very")
        check("An idea", "An idea.\n\n\n\nDifferent paragraph.", line: 5)
        check("Snippet", "Snippet", line: 0)
        check("Snippet", "Snippet", line: Int.max)
        check(" \t", "White space")
        check("42", "Section 42")
        check(".*", "Every word.")
        check("Broken", "")
        check("Important", "Important!\n", line: 2)
        let repeated = "Present evidence.\nOther.\nOther.\nOther.\nPresent evidence."
        let range = WritingPassage.match("Present evidence.", in: repeated, nearLine: 5)
        precondition(range == (repeated as NSString).range(of: "Present evidence.", options: .backwards))
        // PDFKit can join an inline variable to the next word, break a long
        // word across lines and render a label as a numbered reference.
        let sample = #"The sample assumes $n$ pixels in $m$ rows yield a density $d=n/(\sigma+m)$, where the parameter $\sigma$ controls the layout (\cref{sec:grid})."#
        let samplePDF = "The sample assumes npixels in mrows yield a den-\nsity d= n/(σ+ m), where the parameter σcontrols\nthe layout (Section 1)."
        let mixedSource = "🐾 Intro.\r\n" + sample + " Another sentence."
        let expected = (mixedSource as NSString).range(of: sample)
        for line in [1, 2] {
            precondition(WritingPassage.match(samplePDF, in: mixedSource, nearLine: line) == expected)
        }
        let withEmoji = "📚 " + sample
        let parts = WritingPassage.protectedParts(in: withEmoji)
        precondition(parts?.map { (withEmoji as NSString).substring(with: $0) } ==
                     ["$n$", "$m$", #"$d=n/(\sigma+m)$"#, #"$\sigma$"#, #"\cref{sec:grid}"#])
        precondition(WritingPassage.protectedParts(in: #"Ordinary text with 5\%."#) == [])
        for invalid in [#"$x"#, #"$$x$$"#, #"\(x"#, #"$\unknown{x}$"#, #"$x{y$"#, #"$x%y$"#,
                        #"\label{foo}"#, #"\citep{unfinished"#, #"\input{draft}"#, #"words % comment"#] {
            precondition(WritingPassage.protectedParts(in: invalid) == nil, invalid)
        }
        for (rendered, tex) in [
            ("We found z = Ct+ ρ on the training set.", #"We found \(z = C t + \rho\) on the training set."#),
            ("We follow earlier work (Doe et al., 2022) on data.", #"We follow earlier work \citep{doe} on data."#),
            ("The index from Section 1 affects results.", #"The index from Section~\ref{sec:model} affects results."#),
            ("The rate α1 improves by 5%.", #"The rate $\alpha_1$ improves by $5\%$."#),
            ("We calculate\nk\nx =\nκ+t over all trials.", #"We calculate $x=\frac{k}{\kappa+t}$ over all trials."#)
        ] {
            precondition(WritingPassage.match(rendered, in: tex, nearLine: 1) ==
                         NSRange(location: 0, length: tex.utf16.count), rendered)
        }
        for invalid in [sample + "\n" + sample, "% " + sample, "\\custom{" + sample + "}",
                        "\\begin{verbatim}" + sample + "\\end{verbatim}",
                        sample.replacingOccurrences(of: "$n$", with: "$r$"),
                        sample.replacingOccurrences(of: "$m$", with: #"\custom{t}"#),
                        sample.replacingOccurrences(of: "yield", with: "ignored words yield")] {
            precondition(WritingPassage.match(samplePDF, in: invalid, nearLine: 1) == nil)
        }
        precondition(WritingPassage.match("The x test.", in: "The $x$ test.", nearLine: 1) == nil)
        precondition(WritingPassage.match("We use k time", in: "We use $k$ times.", nearLine: 1) == nil)

        print("Writing passage checks passed.")
    }
}
