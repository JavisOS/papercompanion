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

        guard let area = neighborhood(nearLine, in: text) else { return nil }
        let lower = area.location
        let upper = NSMaxRange(area)
        // Include enough of the surrounding lines to match a whole multi-line paragraph.
        let padding = query.utf16.count * 3
        let searchStart = max(0, lower - padding)
        let searchEnd = min(text.length, upper + padding)
        let search = NSRange(location: searchStart, length: searchEnd - searchStart)
        var result: NSRange?
        var ambiguous = false
        pattern.enumerateMatches(in: source, options: .withTransparentBounds, range: search) { hit, _, stop in
            guard let range = hit?.range(at: 1), range.location < upper, NSMaxRange(range) > lower else { return }
            if result != nil {
                ambiguous = true
                stop.pointee = true
            } else {
                result = range
            }
        }
        guard !ambiguous else { return nil }
        if let result, !isProse(result, in: source) { return nil }
        // Plain "k" and "$k$" can produce identical PDF text. Count both
        // kinds together so neither occurrence wins by search order.
        return mixedMatch(query, in: source, area: area, plain: result)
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

    private static func neighborhood(_ nearLine: Int, in text: NSString) -> NSRange? {
        guard nearLine > 0, nearLine <= text.length else { return nil }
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
        return NSRange(location: lower, length: upper - lower)
    }

    // Accept only complete inline constructs that can be lifted out of a
    // replacement and reinserted verbatim. All offsets are relative to selection.
    static func protectedParts(in selection: String) -> [NSRange]? {
        let text = selection as NSString
        var parts: [NSRange] = []
        var cursor = 0
        while cursor < text.length {
            let remaining = NSRange(location: cursor, length: text.length - cursor)
            let special = text.rangeOfCharacter(from: delimiters, range: remaining)
            guard special.location != NSNotFound else { break }
            let pending = NSRange(location: special.location, length: text.length - special.location)
            guard let match = inline.firstMatch(in: selection, options: .anchored, range: pending) else { return nil }
            cursor = NSMaxRange(match.range)
            if match.range(at: 1).location != NSNotFound { continue } // escaped literal
            for i in 2...3 where match.range(at: i).location != NSNotFound {
                let expression = text.substring(with: match.range(at: i))
                guard mathText(expression) != nil else { return nil }
            }
            parts.append(match.range)
        }
        return parts
    }

    private static let delimiters = CharacterSet(charactersIn: #"\{}[]$%_^&#~"#)
    private static let inline = try! NSRegularExpression(pattern:
        #"(\\[$&%_#])|\$([^$&\r\n]{1,512})\$|\\\(([^$&\r\n]{1,512}?)\\\)"#
        + #"|~?\\(?:[cC]ref|ref|eqref|autoref|[cC]ite[pt]?|parencite|textcite)\*?(?:\[[\p{L}\d .,:;-]{1,80}\]){0,2}\{[\p{L}\d:._,/+\- ]{1,512}\}"#
    )

    private static let mathCommands: [String: String] = {
        let names = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon phi chi psi omega".split(separator: " ")
        var commands = ["times": "×", "cdot": "·", "pm": "±", "leq": "≤", "geq": "≥", "neq": "≠",
                        "to": "→", "in": "∈", "infty": "∞", "sum": "∑", "approx": "≈", "log": "log",
                        "frac": "", "tfrac": "", "mathrm": "", "mathbf": "", "mathcal": "", "left": "", "right": ""]
        for (name, glyph) in zip(names, "αβγδεζηθικλμνξοπρστυφχψω") {
            commands[String(name)] = String(glyph)
            commands[name.capitalized] = glyph.uppercased()
        }
        return commands
    }()

    private static func mathText(_ source: String) -> String? {
        var output = ""
        var rest = source[...]
        var depth = 0
        while let c = rest.popFirst() {
            switch c {
            case "{": depth += 1
            case "}":
                guard depth > 0 else { return nil }
                depth -= 1
            case "%", "#": return nil
            case "\\":
                if rest.first == "%" {
                    output.append("%")
                    rest.removeFirst()
                    continue
                }
                let name = rest.prefix { $0.isLetter && $0.isASCII }
                guard let value = mathCommands[String(name)] else { return nil }
                output += value
                rest = rest.dropFirst(name.count)
            case "^", "_": continue
            default: if !c.isWhitespace { output.append(c) }
            }
        }
        return depth == 0 && !output.isEmpty ? output : nil
    }

    /// A PDF may join math to the next word or render \cref as "Section 2".
    /// Enumerate ranges bounded by the selected prose, then check *all* of the
    /// intervening text and every protected atom against the same PDF selection.
    private static func mixedMatch(_ query: String, in source: String, area: NSRange, plain: NSRange?) -> NSRange? {
        let size = query.utf16.count
        let text = source as NSString
        let first = query.prefix(while: \.isLetter)
        guard (1...8192).contains(size), !first.isEmpty, let last = query.last,
              let prefix = pattern(for: String(first)) else { return plain }
        let limit = 3 * size + 512
        let start = max(0, area.location - limit)
        let search = NSRange(location: start, length: min(text.length, NSMaxRange(area) + limit) - start)
        let openers = CharacterSet(charactersIn: "$~\\")
        guard text.rangeOfCharacter(from: openers, range: search).location != NSNotFound else { return plain }
        let tail = last.isLetter ? String(query.reversed().prefix(while: \.isLetter).reversed()) : String(last)
        let boundary = last.isLetter || last.isNumber ? #"(?![\p{L}\p{M}\p{N}_])"# : ""
        let endings = try? NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: tail) + boundary + #"|[}$]"#)
        let ends = endings?.matches(in: source, range: search).map { NSMaxRange($0.range) } ?? []
        let pdf = compact(query.replacingOccurrences(of: #"(?<=\p{L})[-‐]\s*\R\s*(?=\p{L})"#,
                                                     with: "", options: .regularExpression))
        var answer = plain
        var attempts = 0
        for hit in prefix.matches(in: source, options: .withTransparentBounds, range: search) {
            let lower = hit.range.location
            if lower >= NSMaxRange(area) { break }
            let bound = min(NSMaxRange(search), lower + limit)
            let opening = text.rangeOfCharacter(from: openers,
                                                range: NSRange(location: lower, length: bound - lower)).location
            guard opening != NSNotFound,
                  pdf.hasPrefix(compact(text.substring(with: NSRange(location: lower, length: opening - lower)))) else { continue }
            for upper in ends where upper > area.location && upper >= lower + size / 2 {
                if upper > bound { break }
                guard upper > opening else { continue }
                attempts += 1
                guard attempts <= 128 else { return nil }
                let candidate = NSRange(location: lower, length: upper - lower)
                let selected = text.substring(with: candidate)
                guard let parts = protectedParts(in: selected), !parts.isEmpty,
                      matches(pdf, source: selected as NSString, parts: parts),
                      isProse(NSRange(location: lower, length: 0), in: source) else { continue }
                guard answer == nil else { return nil }
                answer = candidate
            }
        }
        return answer
    }

    private static func compact(_ value: String) -> String {
        value.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "–", with: "--")
            .replacingOccurrences(of: "—", with: "---")
            .replacingOccurrences(of: "−", with: "-")
            .filter { !$0.isWhitespace && $0 != "\u{00ad}" }
    }

    // PDFKit may emit the numerator on a separate line before the baseline.
    // Allow this alternate order only for one simple, fully parsed fraction.
    private static let fraction = try! NSRegularExpression(pattern: #"^(.*?)\\t?frac\{([^{}]+)\}\{([^{}]+)\}(.*)$"#)

    private static func mathPattern(_ expression: String) -> String? {
        guard let rendered = mathText(expression) else { return nil }
        let literal = NSRegularExpression.escapedPattern(for: compact(rendered))
        let raw = expression as NSString
        guard let hit = fraction.firstMatch(in: expression, range: NSRange(location: 0, length: raw.length)),
              let before = mathText(raw.substring(with: hit.range(at: 1))),
              let numerator = mathText(raw.substring(with: hit.range(at: 2))),
              rendered.hasPrefix(before + numerator) else { return literal }
        let reordered = numerator + before + rendered.dropFirst(before.count + numerator.count)
        return "(?:" + literal + "|" + NSRegularExpression.escapedPattern(for: compact(reordered)) + ")"
    }

    private static func matches(_ pdf: String, source: NSString, parts: [NSRange]) -> Bool {
        var pattern = "^"
        var evidence = 0
        var words = 0
        var cursor = 0
        func appendProse(to end: Int) {
            let fragment = source.substring(with: NSRange(location: cursor, length: end - cursor))
            let count = fragment.split { !$0.isLetter }.filter { $0.count >= 2 }.count
            if count > 0 { evidence += 1; words += count }
            pattern += NSRegularExpression.escapedPattern(for: compact(fragment.replacingOccurrences(of: "\\", with: "")))
        }
        for part in parts {
            appendProse(to: part.location)
            let atom = source.substring(with: part)
            if atom.hasPrefix("$") || atom.hasPrefix("\\(") {
                let n = atom.hasPrefix("$") ? 1 : 2
                guard let rendered = mathPattern(String(atom.dropFirst(n).dropLast(n))) else { return false }
                pattern += rendered
            } else if atom.lowercased().prefix(while: { $0 != "{" }).contains("cite") {
                pattern += #"(?:\[[\d,;.-]{1,60}\]|(?:\p{L}+(?:etal\.)?)?\([^()]{0,95}\d{4}[^()]{0,95}\))"#
            } else {
                pattern += #"(?i:(?:section|sec\.|§|figure|fig\.|table|appendix|equation|eq\.|theorem|lemma)?(?:\(?\d+(?:\.\d+)*\)?|[A-Z](?:\.\d+)*))"#
            }
            cursor = NSMaxRange(part)
        }
        appendProse(to: source.length)
        guard words >= 3, evidence >= 2 else { return false }
        return pdf.range(of: pattern + "$", options: .regularExpression) != nil
    }
}
