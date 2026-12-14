import CoreGraphics
import CoreText
import Foundation
import PDFKit

@main
struct CheckVocabularySampling {
    @MainActor
    static func main() async throws {
        // The legacy first group spans the paper. Later groups cover the rest
        // without overlap, including when 12 divides the page count exactly.
        for count in [13, 23, 24, 25, 49] {
            let pdf = makePDF(pages: count, rows: 2)
            let groups = (count + 11) / 12
            var visited = Set<Int>()
            for round in 0..<groups {
                let sample = try await VocabularyExtraction.sample(pdf, round: round)
                if round == 0 { precondition(sample.count == 12 && sample[1] != nil && sample[count] != nil) }
                precondition((1...12).contains(sample.count))
                precondition(visited.isDisjoint(with: sample.keys))
                visited.formUnion(sample.keys)
            }
            precondition(visited == Set(1...count))
        }

        let short = makePDF(pages: 1, rows: 6)
        let all = try await VocabularyExtraction.sample(short)
        let back = try await VocabularyExtraction.sample(short, round: 1)
        let front = try await VocabularyExtraction.sample(short, round: 2)
        precondition(all[1] == front[1]! + "\n" + back[1]!)
        let repeated = try await VocabularyExtraction.sample(makePDF(pages: 1, rows: 6), round: 1)
        precondition(repeated == back)

        let slides = makePDF(pages: 3, rows: 1)
        let even = try await VocabularyExtraction.sample(slides, round: 1)
        let odd = try await VocabularyExtraction.sample(slides, round: 2)
        precondition(Set(even.keys) == [2] && Set(odd.keys) == [1, 3])

        let long = makePDF(pages: 8, rows: 30)
        let first = try await VocabularyExtraction.sample(long)
        let next = try await VocabularyExtraction.sample(long, round: 1)
        precondition((10_000...12_000).contains(first.values.reduce(0) { $0 + $1.count }))
        precondition(next.values.reduce(0) { $0 + $1.count } <= 12_000)
        precondition(first.count == 8 && next.count == 8)
        for (page, text) in first {
            precondition(Set(text.split(separator: "\n")).isDisjoint(with: next[page]!.split(separator: "\n")))
        }

        let sparse = try await VocabularyExtraction.sample(makePDF(pages: 13, rows: 1, onlyPage: 12))
        precondition(sparse.count == 1 && sparse[12] != nil)
        let task = Task { @MainActor in try await VocabularyExtraction.sample(long) }
        task.cancel()
        do {
            _ = try await task.value
            preconditionFailure("Cancelled sampling should not return a batch")
        } catch is CancellationError {}
        print("Vocabulary sampling checks passed.")
    }

    private static func makePDF(pages: Int, rows: Int, onlyPage: Int? = nil) -> PDFDocument {
        let data = NSMutableData()
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        var bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = CGContext(consumer: consumer, mediaBox: &bounds, nil)!
        let font = CTFontCreateWithName("TimesNewRomanPSMT" as CFString, 11, nil)
        for page in 1...pages {
            context.beginPDFPage(nil)
            if onlyPage == nil || onlyPage == page {
                for row in 0..<rows {
                    let text = "The experiment on page \(page) explores a different application in condition \(row)."
                    context.textPosition = CGPoint(x: 60, y: 695 - row * 18)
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
