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
        print("Writing passage checks passed.")
    }
}
