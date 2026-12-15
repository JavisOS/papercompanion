import Foundation
import NaturalLanguage
import PDFKit

@MainActor
enum WritingSentence {
    static func selection(on page: PDFPage, at point: CGPoint) -> PDFSelection? {
        // A glyph index from characterIndex(at:) can drift away from the UTF-16
        // text after ligatures, synthesized spaces and line breaks. Anchor both
        // ends of the conversion in PDFKit's selection ranges instead.
        guard var word = page.selectionForWord(at: point) else { return nil }
        let bounds = word.bounds(for: page)
        guard bounds.insetBy(dx: -1, dy: -1).contains(point) else { return nil }
        // At the edge of a glyph PDFKit may return the adjacent space.
        // Only accept a neighbor if it covers the original click.
        if point.x < bounds.minX || point.x >= bounds.maxX {
            let probe = CGPoint(x: point.x + (point.x < bounds.minX ? -1 : 1), y: point.y)
            if let neighbor = page.selectionForWord(at: probe), neighbor.bounds(for: page).contains(point) {
                word = neighbor
            }
        }
        guard word.numberOfTextRanges(on: page) == 1, let raw = page.string else { return nil }
        let hit = word.range(at: 0, on: page)
        let joined = raw.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        let text = joined as NSString
        guard hit.location >= 0, hit.location < text.length, hit.length > 0,
              hit.length <= text.length - hit.location else { return nil }

        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.setLanguage(.english)
        tokenizer.string = joined
        let span = tokenizer.tokenRange(at: String.Index(utf16Offset: hit.location, in: joined))
        let range = NSRange(span, in: joined)
        let body = CharacterSet.whitespacesAndNewlines.inverted
        let start = text.rangeOfCharacter(from: body, options: [], range: range)
        let end = text.rangeOfCharacter(from: body, options: .backwards, range: range)
        guard start.location != NSNotFound, end.location != NSNotFound else { return nil }
        let sentence = NSRange(location: start.location, length: NSMaxRange(end) - start.location)
        guard NSLocationInRange(hit.location, sentence),
              NSMaxRange(sentence) <= page.numberOfCharacters,
              let selection = page.selection(for: sentence) else { return nil }

        // The union of a wrapped sentence's bounds also covers unrelated text.
        // Require the actual row at the click to contain the anchor.
        let rows = selection.selectionsByLine()
        func coversHit(_ row: PDFSelection) -> Bool {
            guard row.bounds(for: page).insetBy(dx: -1, dy: -1).contains(point) else { return false }
            return (0..<row.numberOfTextRanges(on: page)).contains {
                NSLocationInRange(hit.location, row.range(at: $0, on: page))
            }
        }
        guard let anchor = rows.firstIndex(where: coversHit) else { return nil }

        // Unpunctuated headings and gutters can be read as part of the first
        // sentence. Ignore preceding rows separated by a distinct layout break.
        let crop = page.bounds(for: .cropBox)
        for i in (0..<anchor).reversed() {
            let before = rows[i].bounds(for: page)
            let after = rows[i + 1].bounds(for: page)
            let gutter = before.maxX < crop.minX + crop.width * 0.12
                && Int(rows[i].string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") != nil
            let heading = before.height > after.height * 1.15 && before.minY > after.maxY + after.height * 0.35
            guard gutter || heading else { continue }
            guard rows[i + 1].numberOfTextRanges(on: page) > 0 else { return nil }
            let newStart = rows[i + 1].range(at: 0, on: page).location
            guard NSLocationInRange(newStart, sentence), newStart <= hit.location else { return nil }
            let trimmed = NSRange(location: newStart, length: NSMaxRange(sentence) - newStart)
            guard let result = page.selection(for: trimmed),
                  result.selectionsByLine().contains(where: coversHit) else { return nil }
            return result
        }
        return selection
    }
}
