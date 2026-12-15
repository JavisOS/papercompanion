import Foundation

/// SyncTeX identifies a nearby line, not an editable character range. Only offer a
/// replacement when PDF text maps to a unique, contiguous stretch of LaTeX prose.
enum WritingPassage {
    static func match(_ selection: String, in source: String, nearLine: Int) -> NSRange? {
        let text = source as NSString
        let query = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard nearLine > 0, nearLine <= text.length, !query.isEmpty,
              query.utf16.count <= 32_768, query.contains(where: \.isLetter),
              query.rangeOfCharacter(from: CharacterSet(charactersIn: #"\{}^~"#)) == nil,
              let pattern = pattern(for: query) else { return nil }

        // SyncTeX can report the next source line after wrapping. A duplicate in
        // the same neighborhood is ambiguous even when one hit is slightly closer.
        var start = 0
        var lower = 0
        var upper = 0
        for line in 1...(nearLine + 3) {
            guard start < text.length else { break }
            if line == nearLine - 3 { lower = start }
            start = NSMaxRange(text.lineRange(for: NSRange(location: start, length: 0)))
            if line >= nearLine { upper = start }
        }
        guard upper > lower else { return nil }
        // Include enough of the surrounding lines to match a whole multi-line paragraph.
        let padding = query.utf16.count * 3
        let searchStart = max(0, lower - padding)
        let searchEnd = min(text.length, upper + padding)
        let search = NSRange(location: searchStart, length: searchEnd - searchStart)
        var result: NSRange?
        pattern.enumerateMatches(in: source, options: .withTransparentBounds, range: search) { hit, _, stop in
            guard let range = hit?.range(at: 1), range.location < upper, NSMaxRange(range) > lower else { return }
            if result != nil {
                result = nil
                stop.pointee = true
            } else {
                result = range
            }
        }
        guard let result, isProse(result, in: source) else { return nil }
        return result
    }

    private static let typography = try! NSRegularExpression(
        pattern: #"(?<=\p{L})[-‐\u00ad][ \t]*\R\s*(?=\p{L})|\s+|[\u00adﬀﬁﬂﬃﬄﬅﬆ“”‘’–—‐$%_&#]"#
    )

    /// Only the PDF contributes variable spacing and discretionary hyphens. All
    /// punctuation and the UTF-16 offsets in the source stay intact.
    private static func pattern(for query: String) -> NSRegularExpression? {
        let text = query as NSString
        var body = ""
        var cursor = 0
        for match in typography.matches(in: query, range: NSRange(location: 0, length: text.length)) {
            let range = match.range
            body += NSRegularExpression.escapedPattern(for: text.substring(with: NSRange(
                location: cursor, length: range.location - cursor)))
            let token = text.substring(with: range)
            switch token {
            case "$", "%", "_", "&", "#": body += NSRegularExpression.escapedPattern(for: "\\" + token)
            case "“": body += "(?:\u{60}\u{60}|“)"
            case "”": body += "(?:''|”)"
            case "‘": body += "[\u{60}‘]"
            case "’": body += "['’]"
            case "–": body += "(?:--|–)"
            case "—": body += "(?:---|—)"
            case "‐": body += "[-‐]"
            case "\u{00ad}": break
            default:
                if token.first?.isWhitespace == true { body += #"\s++"# }
                else if token.count > 1 { body += "[-‐]?" }
                else { body += "(?:" + token.precomposedStringWithCompatibilityMapping + "|" + token + ")" }
            }
            cursor = NSMaxRange(range)
        }
        body += NSRegularExpression.escapedPattern(for: text.substring(from: cursor))
        if query.first?.isLetter == true || query.first?.isNumber == true { body = #"(?<![\p{L}\p{M}\p{N}_])"# + body }
        if query.last?.isLetter == true || query.last?.isNumber == true { body += #"(?![\p{L}\p{M}\p{N}_])"# }
        // Lookahead makes overlapping occurrences (e.g. "very very very") count too.
        return try? NSRegularExpression(pattern: "(?=(" + body + "))")
    }

    private static let markup = try! NSRegularExpression(
        pattern: #"%[^\r\n]*|\\verb\*?([^a-zA-Z\s])[^\r\n]*?\1|\\(begin|end)\s*\{([^{}%]+)\}|\\([a-zA-Z@]+)\*?\s*\{|\\(?:[a-zA-Z@]+\*?|.)|\$\$?|[{}\[\]]"#
    )
    private static let proseCommands: Set<String> = [
        "emph", "textbf", "textit", "textsl", "textnormal", "textsc", "underline",
        "title", "chapter", "section", "subsection", "subsubsection", "paragraph", "subparagraph",
        "caption", "footnote", "icmltitle", "icmlkeywords", "texttt", "textrm"
    ]
    private static let proseEnvironments: Set<String> = [
        "document", "abstract", "enumerate", "itemize", "description", "quote", "quotation",
        "center", "flushleft", "flushright", "figure", "figure*", "table", "table*",
        "proof", "theorem", "lemma", "corollary", "proposition", "definition", "example", "remark"
    ]

    /// Account for delimiters *outside* the selection, including comments, inline
    /// math and opaque command arguments such as citation keys and reference labels.
    static func isProse(_ range: NSRange, in source: String, manual: Bool = false) -> Bool {
        let text = source as NSString
        var groups: [Bool] = []
        var environments: [String] = []
        var mathEnd: String?
        var safe = true
        markup.enumerateMatches(in: source, range: NSRange(location: 0, length: text.length)) { hit, _, stop in
            guard let hit, hit.range.location < NSMaxRange(range) else { stop.pointee = true; return }
            let token = text.substring(with: hit.range)
            if hit.range.location >= range.location, NSMaxRange(hit.range) <= NSMaxRange(range),
               ["\\%", "\\$", "\\_", "\\&", "\\#"].contains(token) { return }
            guard NSMaxRange(hit.range) <= range.location else {
                safe = false
                stop.pointee = true
                return
            }
            if let end = mathEnd {
                if token == end { mathEnd = nil }
            } else if hit.range(at: 2).location != NSNotFound {
                let name = text.substring(with: hit.range(at: 3))
                if token.hasPrefix("\\begin") { environments.append(name) }
                else if environments.last == name { environments.removeLast() }
            } else if hit.range(at: 4).location != NSNotFound {
                groups.append(proseCommands.contains(text.substring(with: hit.range(at: 4))))
            } else {
                switch token {
                case "$", "$$": mathEnd = token
                case "\\(": mathEnd = "\\)"
                case "\\[": mathEnd = "\\]"
                case "{", "[": groups.append(false)
                case "}", "]": _ = groups.popLast()
                default: break
                }
            }
        }
        guard safe, mathEnd == nil, groups.allSatisfy({ $0 }) else { return false }
        // An explicit source selection may be in a custom conference template.
        // Keep rejecting common math, code and verbatim environments there.
        if manual {
            return environments.allSatisfy {
                !["align", "alignat", "equation", "eqnarray", "displaymath", "math", "gather", "multline",
                  "verbatim", "lstlisting", "minted"].contains($0.trimmingCharacters(in: CharacterSet(charactersIn: "*")))
            }
        }
        return environments.allSatisfy(proseEnvironments.contains)
    }
}
