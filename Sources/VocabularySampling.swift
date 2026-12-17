import CryptoKit
import Foundation
import PDFKit

/// Paragraphs are the visible unit of progress. Sentence fingerprints let a long
/// paragraph span requests and keep unchanged prose covered when a draft reflows.
struct VocabularyIndex {
    static let pieceLimit = 1_200
    struct Batch {
        var pages: [Int: String] = [:]
        var sourceIDs: [String] = []
        var characterCount = 0
        let retry: Bool
    }

    struct Progress {
        let completed: Int
        let total: Int
        let skippedPages: Int
        let next: Batch?
        let restoredLegacy: Bool
        var isComplete: Bool { total > 0 && completed == total }
    }

    private struct Piece {
        let id: String
        let text: String

        init(_ text: String) {
            self.text = text
            self.id = VocabularyIndex.fingerprint(text)
        }
    }

    private struct Paragraph {
        let page: Int
        let pieces: [Piece]
    }

    private let paragraphs: [Paragraph]
    private let skippedPages: Int
    private let legacy: Set<String>

    private static func fingerprint(_ text: String) -> String {
        Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
    }

    /// PDFKit objects stay on the main actor. Yield between pages so a long
    /// local scan can be interrupted without making any network requests.
    @MainActor
    static func build(_ document: PDFDocument, legacyRounds: [Int] = [],
                      onPage: (Int) -> Void = { _ in }) async throws -> VocabularyIndex {
        let count = document.pageCount
        var paragraphs: [Paragraph] = []
        var skipped = 0
        var oldPages: [Int: [String]] = [:]
        var legacySpelling: [String: String] = [:]
        for index in 0..<count {
            try Task.checkCancellation()
            let start = paragraphs.count
            autoreleasepool {
                guard let page = document.page(at: index), (1...30_000).contains(page.numberOfCharacters),
                      let selection = page.selection(for: page.bounds(for: .cropBox)) else { return }
                let joins = lineBreakJoins(in: page.string ?? "")
                // Keep the index's own spelling pass so old sentence fingerprints remain available.
                for block in PDFSelectionLayout(selection: selection, rejoinWrappedWords: false).blocks {
                    guard case .prose(let text) = block else { continue }
                    if text.range(of: #"(?i)^(?:\d+\.?\s+)?(?:references|bibliography|works cited)\b"#,
                                  options: .regularExpression) != nil { break }
                    let sentences = VocabularyExtraction.sentencesIn(text).filter(isBodySentence)
                    if !legacyRounds.isEmpty {
                        let previous = sentences.filter { $0.count <= 400 }
                        if !previous.isEmpty { oldPages[index + 1, default: []] += previous }
                    }
                    let pieces = sentences.flatMap { sentence -> [String] in
                        guard sentence.contains("-"), !joins.isEmpty else { return splitLongSentence(sentence) }
                        var corrected = sentence
                        for (split, joined) in joins where corrected.contains(split) {
                            corrected = corrected.replacingOccurrences(of: "\\b\(split)\\b", with: joined, options: .regularExpression)
                        }
                        if !legacyRounds.isEmpty, corrected != sentence { legacySpelling[sentence] = corrected }
                        return splitLongSentence(corrected)
                    }.map(Piece.init)
                    if !pieces.isEmpty { paragraphs.append(Paragraph(page: index + 1, pieces: pieces)) }
                }
            }
            if paragraphs.count == start { skipped += 1 }
            onPage(index + 1)
            await Task.yield()
        }
        try Task.checkCancellation()
        let legacy = VocabularyLegacy.coveredSentences(pages: oldPages, pageCount: count,
                                                       completedRounds: legacyRounds)
        var oldIDs = Set(legacy.map(fingerprint))
        for (old, new) in legacySpelling where legacy.contains(old) { oldIDs.insert(fingerprint(new)) }
        return VocabularyIndex(paragraphs: paragraphs, skippedPages: skipped, legacy: oldIDs)
    }

    /// Reconstruct only the exact sentence fingerprints previously submitted. If
    /// the draft changed, never silently send neighboring or replacement prose.
    func replay(sourceIDs: [String], pages: [Int]) -> Batch? {
        let requested = Set(sourceIDs)
        guard !requested.isEmpty, requested.count == sourceIDs.count, (1...12).contains(pages.count) else { return nil }
        var remaining = requested
        var batch = Batch(retry: false)
        for paragraph in paragraphs where pages.contains(paragraph.page) {
            let page = paragraph.page
            for piece in paragraph.pieces where remaining.remove(piece.id) != nil {
                let separator = batch.pages[page] == nil ? "" : "\n"
                batch.characterCount += separator.count + piece.text.count
                guard batch.characterCount <= VocabularyExtraction.characterLimit else { return nil }
                batch.pages[page, default: ""] += separator + piece.text
                batch.sourceIDs.append(piece.id)
            }
        }
        guard batch.sourceIDs == sourceIDs, batch.pages.keys.sorted() == pages else { return nil }
        return batch
    }

    func progress(covered: Set<String>, truncated: [[String]], includeLegacy: Bool,
                  characterLimit: Int = VocabularyExtraction.characterLimit) -> Progress {
        let done = includeLegacy ? covered.union(legacy) : covered
        var completed = 0
        // Keep incomplete requests behind unvisited passages. Each manual retry
        // uses at most half the earlier number of sentences, down to one.
        var retries: [String: Int] = [:]
        for ids in truncated {
            for id in ids where !done.contains(id) {
                retries[id] = max(1, ids.count / 2)
            }
        }
        var hasNew = false
        for paragraph in paragraphs {
            if paragraph.pieces.allSatisfy({ done.contains($0.id) }) {
                completed += 1
            } else if !hasNew {
                hasNew = paragraph.pieces.contains { !done.contains($0.id) && retries[$0.id] == nil }
            }
        }
        // A batch must always be able to hold at least one complete sentence fragment.
        let budget = min(VocabularyExtraction.characterLimit, max(Self.pieceLimit, characterLimit))
        let batch = completed == paragraphs.count ? nil :
            nextBatch(done: done, retries: retries, retry: !hasNew, budget: budget)
        return Progress(completed: completed, total: paragraphs.count, skippedPages: skippedPages,
                        next: batch, restoredLegacy: includeLegacy && !legacy.isEmpty)
    }

    private func nextBatch(done: Set<String>, retries: [String: Int], retry: Bool, budget: Int) -> Batch {
        var batch = Batch(retry: retry)
        var included = Set<String>()
        var limit = Int.max
        for paragraph in paragraphs {
            let page = paragraph.page
            var pieces: [Piece] = []
            for piece in paragraph.pieces where !done.contains(piece.id) && (retries[piece.id] != nil) == retry {
                if included.insert(piece.id).inserted { pieces.append(piece) }
            }
            guard !pieces.isEmpty else { continue }
            if batch.pages[page] == nil, batch.pages.count >= 12 { break }
            // Prefer intact paragraphs, splitting only a paragraph that would
            // not fit even in an empty request, or a previously truncated reply.
            let size = pieces.reduce(0) { $0 + $1.text.count + 1 } - (batch.pages[page] == nil ? 1 : 0)
            if !batch.sourceIDs.isEmpty, batch.characterCount + size > budget { break }
            for piece in pieces {
                if let smaller = retries[piece.id] { limit = min(limit, smaller) }
                let separator = batch.pages[page] == nil ? "" : "\n"
                let length = separator.count + piece.text.count
                guard batch.sourceIDs.count < limit,
                      batch.characterCount + length <= budget else { return batch }
                batch.pages[page, default: ""] += separator + piece.text
                batch.characterCount += length
                batch.sourceIDs.append(piece.id)
            }
        }
        return batch
    }

    // Only join an apparent discretionary hyphen if PDFKit reports a real
    // line break and the same page also prints the intact spelling.
    private static func lineBreakJoins(in text: String) -> [String: String] {
        guard let regex = try? NSRegularExpression(pattern: #"\b([a-zA-Z]{2,})[-‐]\h*\R\h*([a-zA-Z]{2,})\b"#) else { return [:] }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return [:] }
        let words = Set(text.split { !$0.isLetter })
        var result: [String: String] = [:]
        for match in matches {
            guard let left = Range(match.range(at: 1), in: text), let right = Range(match.range(at: 2), in: text) else { continue }
            let joined = String(text[left]) + text[right]
            if words.contains(Substring(joined)) { result["\(text[left])-\(text[right])"] = joined }
        }
        return result
    }

    private static func splitLongSentence(_ text: String) -> [String] {
        var rest = text[...]
        var output: [String] = []
        while rest.count > pieceLimit {
            let prefix = rest.prefix(pieceLimit)
            let end = prefix.lastIndex(of: " ") ?? prefix.endIndex
            output.append(String(rest[..<end]))
            rest = rest[end...].drop(while: \.isWhitespace)
        }
        if !rest.isEmpty { output.append(String(rest)) }
        return output
    }

    private static func isBodySentence(_ sentence: String) -> Bool {
        guard sentence.count >= 24,
              sentence.range(of: #"(?i)@|https?://|\b(?:doi|arxiv):|^\[\d+\]|^.{0,30},\s*[A-Z]\."#,
                             options: .regularExpression) == nil else { return false }
        let words = sentence.split { !$0.isASCII || !$0.isLetter }
        return words.filter { $0.count >= 2 && $0.contains(where: \.isLowercase) }.count >= 4
    }
}
