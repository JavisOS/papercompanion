import Foundation
import PDFKit

@MainActor
enum ExplanationPaperSearch {
    private static let excerptLimit = 1_000
    private static let resultLimit = 4
    private static let stopWords: Set<String> = [
        "about", "also", "and", "are", "been", "but", "can", "could", "does", "each", "for", "from", "had", "has",
        "have", "how", "into", "its", "may", "more", "of", "on", "only", "our", "out", "over", "paper", "same",
        "should", "some", "than", "that", "the", "their", "them", "then", "there", "these", "they", "this", "those",
        "through", "using", "was", "were", "what", "when", "where", "which", "who", "why", "will", "with", "would", "you"
    ]
    private static let sectionKeywords: [(String, [String])] = [
        ("摘要", ["abstract"]), ("方法", ["method", "methods", "methodology"]),
        ("实验", ["experiment", "experiments", "evaluation"]), ("数据集", ["dataset", "datasets"]),
        ("基线", ["baseline", "baselines"]), ("消融", ["ablation"]),
        ("局限", ["limitations", "limitation"]), ("限制", ["limitations", "limitation"]),
        ("结论", ["conclusion", "conclusions"]), ("相关工作", ["related work"])
    ]

    private struct Match {
        let excerpt: ExplanationPaperExcerpt
        let score: Int
    }

    static func relatedExcerpts(in document: PDFDocument, question: String,
                                quote: ExplanationQuote?) async throws -> [ExplanationPaperExcerpt] {
        let questionTerms = Set(keywords(in: question).prefix(24))
            .union(sectionKeywords.filter { question.contains($0.0) }.flatMap(\.1))
        let quoteTerms = Set(keywords(in: String((quote?.text ?? "").prefix(1_500))).prefix(20))
            .subtracting(questionTerms)
        let placements = Dictionary(grouping: quote?.placements ?? [], by: \.page)
        guard !(questionTerms.isEmpty && quoteTerms.isEmpty && placements.isEmpty) else { return [] }

        var nearby: [ExplanationPaperExcerpt] = []
        var matches: [Match] = []
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            if index.isMultiple(of: 4) { await Task.yield() }
            guard let page = document.page(at: index), let rawText = page.string, !rawText.isEmpty else { continue }

            let searchableText: String
            if let selected = placements[index], let context = quotePageText(rawText, on: page, placements: selected) {
                if nearby.count < 2, !context.nearby.isEmpty {
                    nearby.append(ExplanationPaperExcerpt(page: index + 1, text: context.nearby))
                }
                searchableText = context.remaining
            } else {
                let text = normalizeSelection(rawText)
                let fallbackQuote = placements[index] == nil ? "" : normalizeSelection(quote?.text ?? "")
                searchableText = fallbackQuote.isEmpty ? text
                    : text.replacingOccurrences(of: fallbackQuote, with: "\n\n", options: .caseInsensitive)
            }

            guard let match = bestMatch(in: searchableText, page: index + 1, questionTerms: questionTerms,
                                        quoteTerms: quoteTerms) else { continue }
            matches.append(match)
            matches.sort { first, second in
                if first.score == second.score { return first.excerpt.page < second.excerpt.page }
                return first.score > second.score
            }
            if matches.count > resultLimit { matches.removeLast() }
        }

        try Task.checkCancellation()
        return nearby + matches.prefix(resultLimit - nearby.count).map(\.excerpt)
    }

    private static func keywords(in text: String) -> [String] {
        var seen: Set<String> = []
        return text.lowercased().split { !$0.isLetter && !$0.isNumber }.compactMap { word in
            let term = String(word)
            guard word.count >= 2, word.contains(where: \.isLetter), !stopWords.contains(term),
                  seen.insert(term).inserted else { return nil }
            return term
        }
    }

    private static func bestMatch(in text: String, page: Int, questionTerms: Set<String>,
                                  quoteTerms: Set<String>) -> Match? {
        var best: Match?
        for paragraph in text.components(separatedBy: "\n\n") {
            var start = paragraph.startIndex
            while start < paragraph.endIndex {
                let end = paragraph.index(start, offsetBy: excerptLimit, limitedBy: paragraph.endIndex) ?? paragraph.endIndex
                let chunk = trimmingPartialWords(paragraph[start..<end], trimStart: start != paragraph.startIndex,
                                                 trimEnd: end != paragraph.endIndex)
                let excerpt = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
                let terms = Set(keywords(in: excerpt))
                let lowercased = excerpt.lowercased()
                let phraseMatches = questionTerms.filter { $0.contains(" ") && lowercased.contains($0) }.count
                let score = (terms.intersection(questionTerms).count + phraseMatches) * 6
                    + terms.intersection(quoteTerms).count * 2
                if score > (best?.score ?? 0) {
                    best = Match(excerpt: ExplanationPaperExcerpt(page: page, text: excerpt), score: score)
                }

                if end == paragraph.endIndex { break }
                start = paragraph.index(end, offsetBy: -180)
            }
        }
        return best
    }

    private static func quotePageText(_ text: String, on page: PDFPage,
                                      placements: [MarkPlacement]) -> (nearby: String, remaining: String)? {
        let source = text as NSString
        let ranges = placements.flatMap { placement -> [NSRange] in
            guard let selection = page.selection(for: placement.bounds) else { return [] }
            return (0..<selection.numberOfTextRanges(on: page)).map { selection.range(at: $0, on: page) }
        }.filter { $0.location >= 0 && $0.location <= source.length && $0.length > 0 && $0.length <= source.length - $0.location }
        guard let first = ranges.map(\.location).min(), let end = ranges.map(NSMaxRange).max() else { return nil }

        let limit = (excerptLimit - 5) / 2
        let beforeStart = max(0, first - limit)
        let afterEnd = end + min(source.length - end, limit)
        let before = nearbyText(in: source, range: NSRange(beforeStart..<first), trimStart: beforeStart > 0, trimEnd: false)
        let after = nearbyText(in: source, range: NSRange(end..<afterEnd), trimStart: false, trimEnd: afterEnd < source.length)
        let parts = [before.suffix(limit), after.prefix(limit)].filter { !$0.isEmpty }
        let earlier = nearbyText(in: source, range: NSRange(0..<beforeStart), trimStart: false, trimEnd: true)
        let later = nearbyText(in: source, range: NSRange(afterEnd..<source.length), trimStart: true, trimEnd: false)
        return (parts.joined(separator: "\n\n…\n\n"), [earlier, later].joined(separator: "\n\n"))
    }

    private static func nearbyText(in text: NSString, range: NSRange, trimStart: Bool, trimEnd: Bool) -> String {
        guard range.length > 0 else { return "" }
        let value = text.substring(with: text.rangeOfComposedCharacterSequences(for: range))
        return normalizeSelection(String(trimmingPartialWords(value[...], trimStart: trimStart, trimEnd: trimEnd)))
    }

    private static func trimmingPartialWords(_ text: Substring, trimStart: Bool, trimEnd: Bool) -> Substring {
        var result = text
        if trimStart, let first = result.prefix(48).firstIndex(where: \.isWhitespace) {
            result = result[first...]
        }
        if trimEnd, let last = result.suffix(48).lastIndex(where: \.isWhitespace) {
            result = result[..<last]
        }
        return result
    }
}
