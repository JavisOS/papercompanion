import Foundation
import PDFKit

extension VocabularyExtraction {
    private static let pageLimit = 12

    /// Use the saved number of successful whole-document requests, not selection lookups.
    /// Cover the paper in evenly spaced groups, rotating excerpts on each pass.
    @MainActor
    static func sample(_ document: PDFDocument, round: Int = 0) async throws -> [Int: String] {
        try Task.checkCancellation()
        let total = document.pageCount
        let groups = max(1, (total + pageLimit - 1) / pageLimit)
        let round = max(round, 0)
        let group = round % groups
        var pages: [Int: [String]] = [:]
        // A group may consist only of figures, scans or references. Try a bounded
        // number of alternatives locally before giving up, never sending empty text.
        for offset in 0..<min(groups, 3) {
            for index in pageIndices(total: total, group: (group + offset) % groups, groups: groups) {
                await Task.yield()
                try Task.checkCancellation()
                let sentences = autoreleasepool { bodySentences(document.page(at: index)) }
                if !sentences.isEmpty { pages[index + 1] = sentences }
            }
            if !pages.isEmpty { break }
        }
        try Task.checkCancellation()
        guard !pages.isEmpty else {
            throw ReaderError.message("抽取的页面中没有可学习的英文正文。可直接选中英文识别，扫描件请先做 OCR 文字识别。")
        }

        // Keep quotas stable when a later excerpt is shorter. This makes each
        // page's consecutive chunks disjoint, even after restarting the app.
        let pass = round / groups
        // On slides or other pages with a single sentence, rotate the pages
        // themselves once the first pass has covered the document.
        if pass > 0, pages.count > 1, pages.values.allSatisfy({ $0.count == 1 }) {
            for (index, page) in pages.keys.sorted().enumerated() where index % 2 != pass % 2 {
                pages.removeValue(forKey: page)
            }
        }
        var result: [Int: String] = [:]
        var remaining = characterLimit
        let sizes = pages.mapValues { $0.reduce(-1) { $0 + 1 + $1.count } }
        for (page, size) in sizes.sorted(by: { ($0.value, $0.key) < ($1.value, $1.key) }) {
            let quota = min(size, remaining / (pages.count - result.count))
            remaining -= quota
            if let sentences = pages[page] {
                result[page] = excerpt(sentences, quota: quota, pass: pass)
            }
        }
        return result
    }

    /// First group includes both ends. Interleave the other pages by their rank
    /// among unvisited pages, without constructing a list of every page in a PDF.
    private static func pageIndices(total: Int, group: Int, groups: Int) -> [Int] {
        if total <= pageLimit { return Array(0..<total) }
        let anchors = (0..<pageLimit).map { $0 * (total - 1) / (pageLimit - 1) }
        if group == 0 { return anchors }
        return stride(from: group - 1, to: total - pageLimit, by: groups - 1).map { rank in
            var index = rank
            for anchor in anchors {
                if anchor > index { break }
                index += 1
            }
            return index
        }
    }

    private static func excerpt(_ sentences: [String], quota: Int, pass: Int) -> String {
        var chunks: [String] = []
        var current = ""
        for sentence in sentences {
            if !current.isEmpty && current.count + 1 + sentence.count > quota {
                chunks.append(current)
                current = ""
            }
            if !current.isEmpty { current += "\n" }
            current += sentence
        }
        chunks.append(current)
        if chunks.count == 1 && pass > 0 && sentences.count > 1 {
            // Even a short paper can have multiple interesting phrases in a
            // paragraph. Revisit alternate halves instead of resending all of it.
            let middle = sentences.count / 2
            let half = pass.isMultiple(of: 2) ? sentences[..<middle] : sentences[middle...]
            return half.joined(separator: "\n")
        }
        return chunks[pass % chunks.count]
    }

    @MainActor
    private static func bodySentences(_ page: PDFPage?) -> [String] {
        guard let page, (1...30_000).contains(page.numberOfCharacters),
              let selection = page.selection(for: page.bounds(for: .cropBox)) else { return [] }
        // Use the same column order, equation and gutter filtering as translation.
        let blocks = PDFSelectionLayout(selection: selection).blocks
        var candidates: [String] = []
        for block in blocks {
            guard case .prose(let text) = block else { continue }
            if text.range(of: #"(?i)^(?:\d+\.?\s+)?(?:references|bibliography|works cited)\b"#,
                          options: .regularExpression) != nil { break }
            candidates += sentencesIn(text).filter(isBodySentence)
        }
        return candidates
    }

    private static func isBodySentence(_ sentence: String) -> Bool {
        guard (24...400).contains(sentence.count),
              sentence.range(of: #"(?i)@|https?://|\b(?:doi|arxiv):|^\[\d+\]|^.{0,30},\s*[A-Z]\."#,
                             options: .regularExpression) == nil else { return false }
        let words = sentence.split { !$0.isASCII || !$0.isLetter }
        return words.filter { $0.count >= 2 && $0.contains(where: \.isLowercase) }.count >= 4
    }
}
