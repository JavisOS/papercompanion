import CoreGraphics
import CoreText
import Foundation
import PDFKit

@main
struct CheckVocabularySampling {
    @MainActor
    static func main() async throws {
        for count in [1, 12, 13, 23, 24, 25, 49] {
            let pdf = makePDF(pages: count, rows: 2)
            let index = try await VocabularyIndex.build(pdf)
            let batches = drain(index)
            precondition(batches.count == (count + 11) / 12)
            let pages = batches.flatMap { $0.pages.keys.sorted() }
            precondition(pages == Array(1...count))
            precondition(batches.flatMap(\.sourceIDs).count == count * 2)
        }

        let sparse = try await VocabularyIndex.build(makePDF(pages: 49, rows: 1, onlyPage: 12))
        let firstSparse = sparse.progress(covered: [], truncated: [], includeLegacy: false)
        precondition(firstSparse.total == 1 && firstSparse.skippedPages == 48)
        precondition(firstSparse.next?.pages[12] != nil)

        // A dense PDF should reach the character budget before the page limit.
        let pdf = makePDF(pages: 8, rows: 30)
        let index = try await VocabularyIndex.build(pdf)
        let batches = drain(index)
        let first = batches[0]
        precondition(batches.count == 2 && first.pages.count < 8 && first.characterCount > 9_500)
        precondition(batches.flatMap(\.sourceIDs).count == 8 * 30)
        let restarted = try await VocabularyIndex.build(makePDF(pages: 8, rows: 30))
        let remaining = restarted.progress(covered: Set(first.sourceIDs), truncated: [], includeLegacy: false)
        precondition(remaining.next?.pages == batches[1].pages)

        // A truncated answer must not push unseen text behind a paid retry.
        let deferred = [first.sourceIDs]
        let partial = index.progress(covered: [], truncated: deferred, includeLegacy: false)
        precondition(partial.completed == 0 && partial.next?.pages == batches[1].pages)
        precondition(partial.next?.retry == false)
        let retry = index.progress(covered: Set(batches[1].sourceIDs), truncated: deferred, includeLegacy: false)
        precondition(retry.next?.retry == true)
        precondition(retry.next!.sourceIDs.count <= first.sourceIDs.count / 2)
        _ = drain(index, truncated: deferred)

        // A legacy pass covered only the beginnings of these paragraphs.
        let migrated = try await VocabularyIndex.build(pdf, legacyRounds: [0])
        let restored = migrated.progress(covered: [], truncated: [], includeLegacy: true)
        precondition(restored.restoredLegacy && !restored.isComplete)
        precondition(restored.next?.pages[1]?.contains("condition 0.") == false)
        precondition(restored.next?.pages[1]?.contains("condition 29.") == true)
        precondition(migrated.progress(covered: [], truncated: [], includeLegacy: false).next?.pages == first.pages)

        // Long prose without sentence punctuation must not be omitted.
        let long = try await VocabularyIndex.build(makePDF(pages: 1, rows: 30, continuous: true))
        let contents = drain(long).flatMap { $0.pages.values }.joined()
        precondition(contents.contains("condition 0") && contents.contains("condition 29"))

        let wrapped = try await VocabularyIndex.build(makePDF(pages: 1, rows: 4, wrapped: true))
        let wrappedText = drain(wrapped).first!.pages[1]!
        precondition(wrappedText.contains("retrieval accuracy"))
        precondition(wrappedText.contains("well-known"))

        let task = Task { @MainActor in try await VocabularyIndex.build(pdf) }
        task.cancel()
        do {
            _ = try await task.value
            preconditionFailure("Cancelled indexing should not return a batch")
        } catch is CancellationError {}
        print("Vocabulary sampling checks passed.")
    }

    private static func drain(_ index: VocabularyIndex, truncated: [[String]] = []) -> [VocabularyIndex.Batch] {
        var covered = Set<String>()
        var batches: [VocabularyIndex.Batch] = []
        while true {
            let progress = index.progress(covered: covered, truncated: truncated, includeLegacy: false)
            guard let batch = progress.next else {
                precondition(progress.isComplete && progress.completed == progress.total)
                return batches
            }
            precondition(!progress.isComplete && !batch.sourceIDs.isEmpty)
            precondition(batch.pages.count <= 12 && batch.characterCount <= 12_000)
            precondition(batch.characterCount == batch.pages.values.reduce(0) { $0 + $1.count })
            precondition(covered.isDisjoint(with: batch.sourceIDs))
            precondition(Set(batch.sourceIDs).count == batch.sourceIDs.count)
            covered.formUnion(batch.sourceIDs)
            batches.append(batch)
        }
    }

    private static func makePDF(pages: Int, rows: Int, onlyPage: Int? = nil, continuous: Bool = false,
                                wrapped: Bool = false) -> PDFDocument {
        let data = NSMutableData()
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        var bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = CGContext(consumer: consumer, mediaBox: &bounds, nil)!
        let font = CTFontCreateWithName("TimesNewRomanPSMT" as CFString, 11, nil)
        for page in 1...pages {
            context.beginPDFPage(nil)
            if onlyPage == nil || onlyPage == page {
                for row in 0..<rows {
                    let lines = ["Our work improves re-", "trieval accuracy in academic papers.",
                                 "We also study retrieval using a well-", "known method for ranking search results."]
                    let text = wrapped ? lines[row]
                        : "The experiment on page \(page) explores a different application in condition \(row)" + (continuous ? "" : ".")
                    context.textPosition = CGPoint(x: 60, y: 695 - row * (wrapped ? 13 : 18))
                    let line = CFAttributedStringCreate(nil, text as CFString, [kCTFontAttributeName: font] as CFDictionary)!
                    CTLineDraw(CTLineCreateWithAttributedString(line), context)
                }
            }
            context.endPDFPage()
        }
        context.closePDF()
        return PDFDocument(data: data as Data)!
    }
}
