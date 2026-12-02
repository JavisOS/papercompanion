import AppKit
import CoreText
import PDFKit

struct PDFSelectionLayout {
    let blocks: [Block]

    enum Block: Equatable {
        case prose(String)
        case formula(Formula)
    }

    struct Formula: Equatable {
        let text: String
        let page: PDFPage
        let bounds: CGRect
    }

    static func listItem(in text: String) -> (marker: String, body: String)? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = listMarker.firstMatch(in: text, range: range),
              let markerRange = Range(match.range(at: 1), in: text),
              let prefix = Range(match.range, in: text) else { return nil }
        let body = text[prefix.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return (String(text[markerRange]), body)
    }

    init(selection: PDFSelection) {
        let lines = selection.selectionsByLine().compactMap(Line.init(selection:))
        if lines.isEmpty {
            let text = normalizeSelection(selection.string ?? "")
            blocks = text.isEmpty ? [] : [.prose(text)]
            return
        }

        // PDFKit can return the terms above and below a fraction as separate lines.
        // Start from lines with math operators, then include neighboring math fragments.
        var output: [Block] = []
        var start = 0
        while start < lines.count {
            let page = lines[start].page
            let end = lines[start...].firstIndex { $0.page !== page } ?? lines.endIndex
            Self.appendPage(Array(lines[start..<end]), to: &output)
            start = end
        }
        blocks = output
    }

    private struct Line {
        let selection: PDFSelection
        let text: String
        let page: PDFPage
        let bounds: CGRect
        let hasProse: Bool
        let hasOperator: Bool
        let hasEquationNumber: Bool
        let listItem: (marker: String, body: String)?

        init?(selection: PDFSelection) {
            guard let page = selection.pages.first,
                  let text = selection.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            let bounds = selection.bounds(for: page)
            guard !bounds.isEmpty, !bounds.isInfinite else { return nil }
            self.selection = selection
            self.text = text
            self.page = page
            self.bounds = bounds
            listItem = PDFSelectionLayout.listItem(in: text)
            let source = NSRange(text.startIndex..., in: text)
            let words = PDFSelectionLayout.words.matches(in: text, range: source)
            hasProse = words.count >= 2 || words.contains { $0.range.length >= 5 }
                || PDFSelectionLayout.connectives.contains(text.lowercased())
            hasOperator = PDFSelectionLayout.operators.firstMatch(in: text, range: source) != nil
                && text.contains { $0.isLetter || $0.isNumber }
            hasEquationNumber = PDFSelectionLayout.equationNumber.firstMatch(in: text, range: source) != nil
        }

        func textWithScripts() -> String {
            guard let attributed = selection.attributedString, attributed.length > 1 else { return text }
            return PDFSelectionLayout.preservingScripts(in: attributed) ?? text
        }
    }

    private static let words = try! NSRegularExpression(pattern: #"[A-Za-z]{2,}"#)
    private static let listMarker = try! NSRegularExpression(
        pattern: #"^([•◦▪▫‣∙●○⁃]|(?:[-–—]|\d{1,3}[.．、)]|[A-Za-z]\)|\([A-Za-z0-9]{1,3}\)|（[A-Za-z0-9]{1,3}）)(?=\h|$))\h*"#
    )
    private static let connectives: Set<String> = ["the", "and", "for", "with", "from", "of", "to", "in", "as", "it", "but", "or", "by"]
    private static let operators = try! NSRegularExpression(
        pattern: #"[=≔≤≥≈≡≠→↔∑∏∫√±×÷∈⊂∥]|(?<![\p{L}\p{N}_])[\p{L}\p{N}]\s*[+\-−/]\s*[\p{L}\p{N}](?![\p{L}\p{N}_])|\)\s*/\s*\("#
    )
    private static let equationNumber = try! NSRegularExpression(pattern: #"\(\d+(?:\.\d+)*[a-z]?\)$"#)
    private static let pdfBaselineOffset = NSAttributedString.Key(kCTBaselineOffsetAttributeName as String)

    private static func preservingScripts(in text: NSAttributedString) -> String? {
        let range = NSRange(location: 0, length: text.length)
        var bodySize: CGFloat = 0
        text.enumerateAttribute(.font, in: range) { font, _, _ in
            bodySize = max(bodySize, (font as? NSFont)?.pointSize ?? 0)
        }
        guard bodySize > 0 else { return nil }

        // PDFKit stores text raised/lowered relative to a line under Core Text's baseline key.
        let raw = text.string as NSString
        var scripts: [(range: NSRange, replacement: String)] = []
        text.enumerateAttributes(in: range) { attributes, run, _ in
            guard run.location > 0, run.length <= 8,
                  let font = attributes[.font] as? NSFont, font.pointSize < bodySize * 0.86,
                  let offset = (attributes[pdfBaselineOffset] as? NSNumber)?.doubleValue,
                  abs(offset) >= bodySize * 0.08 else { return }
            let contents = raw.substring(with: run)
            let value = contents.trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty,
                  value.allSatisfy({ $0.isLetter || $0.isNumber || "+-−±".contains($0) }) else { return }
            let glyphs = (contents as NSString).range(of: value)
            let replacementRange = NSRange(location: run.location + glyphs.location, length: glyphs.length)
            scripts.append((replacementRange, (offset > 0 ? "^{" : "_{") + value + "}"))
        }
        guard !scripts.isEmpty else { return nil }
        let result = NSMutableString(string: text.string)
        for script in scripts.reversed() {
            result.replaceCharacters(in: script.range, with: script.replacement)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func appendPage(_ lines: [Line], to output: inout [Block]) {
        let prose = lines.filter(\.hasProse)
        let height = min(30, max(6, median(prose.map { $0.bounds.height }) ?? 10))
        let pitches = zip(lines, lines.dropFirst()).compactMap { previous, next -> CGFloat? in
            let pitch = previous.bounds.midY - next.bounds.midY
            guard previous.hasProse, next.hasProse, abs(previous.bounds.minX - next.bounds.minX) < height * 1.5,
                  pitch >= height * 0.7, pitch <= height * 2.5 else { return nil }
            return pitch
        }
        let shortPitches = pitches.sorted().prefix(max(1, (pitches.count + 1) / 2))
        let typicalPitch = median(Array(shortPitches)) ?? height
        let pitchCeiling = height * (pitches.count > 2 ? 1.7 : 1.28)
        let paragraphGap = max(height * 1.5, min(typicalPitch, pitchCeiling) * 1.35)
        let math = formulaIndices(in: lines, height: height)

        var proseLines: [String] = []
        func flushProse() {
            let text = normalizeSelection(proseLines.joined(separator: "\n"))
            if !text.isEmpty { output.append(.prose(text)) }
            proseLines.removeAll(keepingCapacity: true)
        }

        var index = 0
        while index < lines.count {
            let line = lines[index]
            if math.contains(index) {
                flushProse()
                var bounds = line.bounds
                var text = [line.text]
                index += 1
                while index < lines.count, math.contains(index),
                      nearby(lines[index], bounds: bounds, height: height) {
                    bounds = bounds.union(lines[index].bounds)
                    text.append(lines[index].text)
                    index += 1
                }
                output.append(.formula(Formula(
                    text: text.joined(separator: "\n"),
                    page: line.page,
                    bounds: bounds.insetBy(dx: -2, dy: -2)
                )))
            } else {
                if !proseLines.isEmpty,
                   startsParagraph(line, after: lines[index - 1], height: height, gap: paragraphGap) {
                    flushProse()
                }
                proseLines.append(line.textWithScripts())
                index += 1
            }
        }
        flushProse()
    }

    private static func formulaIndices(in lines: [Line], height: CGFloat) -> Set<Int> {
        var math: Set<Int> = []
        for (index, line) in lines.enumerated() where line.hasOperator && !line.hasProse {
            if math.contains(index) { continue }
            let neighbors = lines[max(0, index - 6)..<min(lines.count, index + 7)]
            let localProse = neighbors.filter(\.hasProse).min { first, second in
                abs(first.bounds.minX - line.bounds.minX) < abs(second.bounds.minX - line.bounds.minX)
            }
            let indent = line.bounds.minX - (localProse?.bounds.minX ?? line.bounds.minX)
            let before = index > 0 ? lines[index - 1] : nil
            let after = index + 1 < lines.count ? lines[index + 1] : nil
            let separated = [before, after].compactMap { $0 }.allSatisfy { neighbor in
                !neighbor.hasProse || abs(neighbor.bounds.midY - line.bounds.midY) > height * 1.6
            }
            guard localProse == nil || indent > height * 1.25 || separated || line.hasEquationNumber else { continue }

            var bounds = line.bounds
            var start = index
            var end = index + 1
            while start > 0, !lines[start - 1].hasProse, nearby(lines[start - 1], bounds: bounds, height: height) {
                start -= 1
                bounds = bounds.union(lines[start].bounds)
            }
            while end < lines.count, !lines[end].hasProse, nearby(lines[end], bounds: bounds, height: height) {
                bounds = bounds.union(lines[end].bounds)
                end += 1
            }
            math.formUnion(start..<end)
        }
        return math
    }

    private static func nearby(_ line: Line, bounds: CGRect, height: CGFloat) -> Bool {
        let verticalGap = max(bounds.minY - line.bounds.maxY, line.bounds.minY - bounds.maxY)
        let horizontalGap = max(bounds.minX - line.bounds.maxX, line.bounds.minX - bounds.maxX)
        if line.hasEquationNumber, abs(line.bounds.midY - bounds.midY) < height * 1.1 {
            return horizontalGap < height * 23
        }
        return verticalGap <= height * 1.85 && horizontalGap <= height * 3
    }

    private static func startsParagraph(_ line: Line, after previous: Line, height: CGFloat, gap: CGFloat) -> Bool {
        if line.listItem != nil { return true }
        let verticalStep = previous.bounds.midY - line.bounds.midY
        if previous.listItem?.body.isEmpty == true, abs(verticalStep) < height * 0.6,
           line.bounds.minX >= previous.bounds.minX {
            return false
        }
        let horizontalGap = max(previous.bounds.minX - line.bounds.maxX, line.bounds.minX - previous.bounds.maxX)
        let indent = line.bounds.minX - previous.bounds.minX
        let startsAnotherColumn = verticalStep < -height * 0.6
            || (horizontalGap > height * 2 && (abs(verticalStep) < height * 0.6 || indent > height * 8))
        let endsSentence = previous.text.last.map { ".?!…”’".contains($0) } ?? false
        let indentedParagraph = previous.listItem == nil && endsSentence && indent > height * 0.6 && indent < height * 2
        return startsAnotherColumn || verticalStep > gap || indentedParagraph
    }

    private static func median(_ values: [CGFloat]) -> CGFloat? {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return nil }
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }
}
