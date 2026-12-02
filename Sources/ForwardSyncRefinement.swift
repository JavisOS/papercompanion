import PDFKit

enum ForwardSyncRefinement {
    struct Anchor {
        let location: LatexPDFLocation
        let left: Double?
        let width: Double?

        func contains(x: Double, pageWidth: Double) -> Bool {
            if let left, let width, left.isFinite, width.isFinite, width > 0, width < pageWidth {
                return x >= left - 7 && x <= left + width + 7
            }
            return abs(x - location.x) <= 80
        }
    }

    private struct Word {
        let value: String
        let range: NSRange
    }

    private struct Context {
        let word: String
        let before: [String]
        let after: [String]
        var competingEvidence = 0

        func evidence(at index: Int, in words: [Word]) -> Int {
            let prior = words.prefix(index).reversed()
            let following = words.dropFirst(index + 1)
            return zip(before, prior).prefix { $0 == $1.value }.count
                + zip(after, following).prefix { $0 == $1.value }.count
        }
    }

    private static let token = try! NSRegularExpression(
        pattern: #"[\p{L}\p{N}][\p{L}\p{M}\p{N}]*(?:['’][\p{L}\p{N}][\p{L}\p{M}\p{N}]*)*"#
    )
    private static let markup = try! NSRegularExpression(pattern: #"%.*|\\(?:[A-Za-z@]+|.)|\$+|[{}~^_&#]"#)

    static func match(
        line: Int, column: Int, in source: String, pdf: Data, anchors: [Anchor]
    ) -> LatexPDFLocation? {
        guard !anchors.isEmpty, anchors.count <= 160,
              let context = sourceContext(in: source, line: line, column: column),
              let document = PDFDocument(data: pdf) else { return nil }
        let byPage = Dictionary(grouping: anchors, by: \.location.page)
        var pages = Set(byPage.keys)
        for (page, group) in byPage where page > 1 && group.contains(where: { $0.location.y < 150 }) {
            // A single source line can wrap across a page break before the first reported box.
            pages.insert(page - 1)
        }
        guard pages.count <= 8 else { return nil }

        var best: (location: LatexPDFLocation, score: Int)?
        var ambiguous = false
        for number in pages.sorted() {
            guard number > 0, number <= document.pageCount, let page = document.page(at: number - 1),
                  let text = page.string, text.utf16.count <= 80_000 else { continue }
            let media = page.pageRef?.getBoxRect(.mediaBox) ?? page.bounds(for: .mediaBox)
            let words = words(in: text as NSString, range: NSRange(location: 0, length: text.utf16.count))
            let local = byPage[number, default: []]
            let nearFollowingPage = byPage[number + 1, default: []].contains { $0.location.y < 150 }
            for (index, word) in words.enumerated() where word.value == context.word {
                let score = context.evidence(at: index, in: words)
                guard score > context.competingEvidence, score >= (best?.score ?? 0),
                      NSMaxRange(word.range) <= page.numberOfCharacters,
                      let selection = page.selection(for: word.range),
                      let selected = selection.string, normalize(selected) == word.value else { continue }
                let bounds = selection.bounds(for: page)
                guard !bounds.isEmpty, !bounds.isInfinite, bounds.height < 34 else { continue }
                let x = bounds.midX - media.minX
                let y = media.maxY - bounds.midY
                let lineHeight = max(8, min(bounds.height, 15))
                let nearLocalBox = local.contains {
                    $0.contains(x: x, pageWidth: media.width)
                        && abs($0.location.y - y) <= (score >= 2 ? lineHeight * 2.4 : lineHeight)
                }
                let nearPageBreak = score >= 2 && nearFollowingPage && y > media.height - 150
                guard nearLocalBox || nearPageBreak else { continue }
                if score == best?.score {
                    ambiguous = true
                } else {
                    best = (LatexPDFLocation(page: number, x: x, y: y, selectionRange: word.range), score)
                    ambiguous = false
                }
            }
        }
        return ambiguous ? nil : best?.location
    }

    private static func sourceContext(in source: String, line: Int, column: Int) -> Context? {
        let source = source.first == "\u{FEFF}" ? String(source.dropFirst()) : source
        let text = source as NSString
        guard line > 0, column > 0, line <= text.length else { return nil }
        var start = 0
        for _ in 1..<line {
            guard start < text.length else { return nil }
            start = NSMaxRange(text.lineRange(for: NSRange(location: start, length: 0)))
        }
        var end = start
        text.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: start, length: 0))
        guard column - 1 <= end - start, end - start <= 64_000 else { return nil }
        let cursor = start + column - 1

        var depth = 0
        var mathEnd: String?
        let range = NSRange(location: start, length: end - start)
        for match in markup.matches(in: source, range: range) {
            if cursor < NSMaxRange(match.range) {
                guard depth == 0, mathEnd == nil, cursor <= match.range.location else { return nil }
                return context(in: text, range: NSRange(location: start, length: match.range.location - start),
                               cursor: cursor)
            }
            let mark = text.substring(with: match.range)
            if mark.hasPrefix("%") { return nil }
            if let delimiter = mathEnd {
                if delimiter == mark { mathEnd = nil }
            } else {
                switch mark {
                case "$", "$$": mathEnd = mark
                case "\\(": mathEnd = "\\)"
                case "\\[": mathEnd = "\\]"
                case "{": depth += 1
                case "}": depth = max(0, depth - 1)
                default: break
                }
            }
            start = NSMaxRange(match.range)
        }
        guard depth == 0, mathEnd == nil else { return nil }
        return context(in: text, range: NSRange(location: start, length: end - start), cursor: cursor)
    }

    private static func context(in text: NSString, range: NSRange, cursor: Int) -> Context? {
        let words = words(in: text, range: range)
        let onWord = words.firstIndex { NSLocationInRange(cursor, $0.range) }
        let afterOpeningPunctuation = words.firstIndex {
            $0.range.location == cursor + 1 && cursor < text.length
                && ["(", "[", "“", "‘"].contains(text.substring(with: NSRange(location: cursor, length: 1)))
        }
        let atWordEnd = words.firstIndex { NSMaxRange($0.range) == cursor }
        guard let index = onWord ?? afterOpeningPunctuation ?? atWordEnd else { return nil }
        let before = words.prefix(index).reversed().prefix(4).map(\.value)
        let after = words.dropFirst(index + 1).prefix(4).map(\.value)
        var context = Context(word: words[index].value, before: before, after: after)
        // A second occurrence may be split by TeX's hyphenation and absent from the PDF word list.
        for other in words.indices where other != index && words[other].value == context.word {
            context.competingEvidence = max(context.competingEvidence, context.evidence(at: other, in: words))
        }
        return context
    }

    private static func words(in text: NSString, range: NSRange) -> [Word] {
        token.matches(in: text as String, range: range).map {
            Word(value: normalize(text.substring(with: $0.range)), range: $0.range)
        }
    }

    private static func normalize(_ word: String) -> String {
        word.precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "’", with: "'")
    }
}
