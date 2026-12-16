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

    init(selection: PDFSelection, rejoinWrappedWords: Bool = true) {
        let lines = selection.selectionsByLine().compactMap(Line.init(selection:))
        if lines.isEmpty {
            let text = normalizeSelection(selection.string ?? "")
            blocks = text.isEmpty ? [] : [.prose(text)]
            return
        }
        if lines.count == 1, let line = lines.first, line.hasProse, !line.touchesNumber,
           PageLayout.margin(for: line, within: line.page.bounds(for: .cropBox)) == nil {
            let spacing = PDFWordSpacing(page: line.page)
            blocks = [.prose(normalizeSelection(spacing.insertingSpaces(in: line.textWithScripts())))]
            return
        }

        let selected = Dictionary(grouping: lines, by: { ObjectIdentifier($0.page) })
        var layouts: [ObjectIdentifier: PageLayout] = [:]
        func layout(for page: PDFPage) -> PageLayout {
            let id = ObjectIdentifier(page)
            if let existing = layouts[id] { return existing }
            let value = PageLayout(page: page)
            layouts[id] = value
            return value
        }

        var output: [Block] = []
        var preceding: (line: Line, index: Int?, isLastBodyLine: Bool)?
        for page in selection.pages {
            guard let selectedLines = selected[ObjectIdentifier(page)] else { continue }
            let geometry = layout(for: page)
            let document = page.document
            let pageIndex = document?.index(for: page)
            let neighbors: [PageLayout]
            if let document, let index = pageIndex, index != NSNotFound {
                neighbors = [index - 1, index + 1].compactMap { otherIndex in
                    guard (0..<document.pageCount).contains(otherIndex),
                          let otherPage = document.page(at: otherIndex) else { return nil }
                    return layout(for: otherPage)
                }
            } else {
                neighbors = []
            }
            let furniture = geometry.furnitureRanges(neighbors: neighbors)
            let kept = selectedLines.flatMap { $0.excluding(furniture) }
            let ordered = geometry.readingOrder(geometry.removingDetachedEquationLabels(from: kept))
            guard let first = ordered.first, let last = ordered.last else { continue }
            let body = geometry.readingOrder(geometry.lines.flatMap { $0.excluding(furniture) }.filter(\.hasProse))
            let firstBodyLine = geometry.coversTextEdge(first, in: body.first, leading: true)
            let lastLeftLine = body.last { geometry.region(for: $0) == .left }
            let firstRightLine = body.first { geometry.region(for: $0) == .right }
            let columnContinuations = Set(ordered.indices.dropFirst().filter { index in
                let previous = ordered[index - 1]
                let current = ordered[index]
                return geometry.coversTextEdge(previous, in: lastLeftLine, leading: false)
                    && geometry.coversTextEdge(current, in: firstRightLine, leading: true)
                    && Self.continuesSentence(from: previous, to: current)
            })
            let boundary = output.count
            var spellings = Set<String>()
            if rejoinWrappedWords && ordered.contains(where: { $0.text.hasSuffix("-") || $0.text.hasSuffix("‐") }) {
                // Only inspect already loaded lines. No document search or network lookup.
                for nearby in [geometry] + neighbors {
                    for line in nearby.lines {
                        let words = line.text.lowercased().split { !$0.isLetter && $0 != "-" && $0 != "‐" }
                        for word in words where word.count >= 4 && word.last?.isLetter == true {
                            spellings.insert(String(word).replacingOccurrences(of: "‐", with: "-"))
                        }
                    }
                }
            }
            Self.appendPage(ordered, continuingAt: columnContinuations, spellings: spellings, to: &output)
            if let preceding, preceding.isLastBodyLine, firstBodyLine,
               let pageIndex, pageIndex != NSNotFound, preceding.index == pageIndex - 1,
               Self.continuesSentence(from: preceding.line, to: first),
               boundary > 0, boundary < output.count,
               case .prose(let previous) = output[boundary - 1], case .prose(let following) = output[boundary] {
                output[boundary - 1] = .prose(normalizeSelection(previous + "\n" + following))
                output.remove(at: boundary)
            }
            preceding = (last, pageIndex, geometry.coversTextEdge(last, in: body.last, leading: false))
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
        let textRanges: [NSRange]

        var touchesNumber: Bool { text.first?.isASCII == true && text.first?.isNumber == true
            || text.last?.isASCII == true && text.last?.isNumber == true }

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
            textRanges = (0..<selection.numberOfTextRanges(on: page))
                .map { selection.range(at: $0, on: page) }
                .filter { $0.location != NSNotFound && $0.length > 0 }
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

        func excluding(_ removed: [NSRange]) -> [Line] {
            guard textRanges.contains(where: { source in
                removed.contains { NSIntersectionRange(source, $0).length > 0 }
            }) else { return [self] }
            var ranges = textRanges
            for range in removed {
                ranges = ranges.flatMap { source -> [NSRange] in
                    let overlap = NSIntersectionRange(source, range)
                    guard overlap.length > 0 else { return [source] }
                    return [
                        NSRange(location: source.location, length: overlap.location - source.location),
                        NSRange(location: NSMaxRange(overlap), length: NSMaxRange(source) - NSMaxRange(overlap))
                    ].filter { $0.length > 0 }
                }
            }
            return ranges.compactMap { page.selection(for: $0).flatMap(Line.init(selection:)) }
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

    private enum Region {
        case left, right, spanning
    }

    private struct PageLayout {
        enum VerticalMargin {
            case top, bottom
        }

        let page: PDFPage
        let bounds: CGRect
        let lines: [Line]
        let height: CGFloat
        let divider: CGFloat?
        let gutterRanges: [NSRange]

        var hasColumns: Bool { divider != nil }

        init(page: PDFPage) {
            self.page = page
            let bounds = page.bounds(for: .cropBox)
            self.bounds = bounds
            let lines = page.selection(for: bounds)?.selectionsByLine().compactMap(Line.init(selection:)) ?? []
            self.lines = lines
            let prose = lines.filter(\.hasProse)
            let height = min(30, max(6, median(prose.map { $0.bounds.height }) ?? 10))
            self.height = height
            let merged = prose.compactMap { Self.mergedNumber(in: $0, height: height) }
            let replacements = Dictionary(merged.map { ($0.originalRange, $0.body) }, uniquingKeysWith: { first, _ in first })
            let cleaned = lines.map { line in
                line.textRanges.first.flatMap { replacements[$0] } ?? line
            }
            let cleanProse = cleaned.filter(\.hasProse)
            let divider = Self.columnDivider(in: cleanProse, pageBounds: bounds, height: height)
            self.divider = divider
            let bodyFragments = cleaned.filter { $0.text.contains(where: \.isLetter) }
            let regularRails = Self.regularOuterRails(in: lines, beside: cleanProse, frame: bounds, height: height)
            let sameRowLabels = Self.gutterNumbers(in: lines, beside: bodyFragments, merged: merged, divider: divider, height: height)
            gutterRanges = Array(Set(regularRails + sameRowLabels))
        }

        func region(for line: Line) -> Region {
            guard let divider else { return .spanning }
            if line.bounds.maxX <= divider { return .left }
            if line.bounds.minX >= divider { return .right }
            return .spanning
        }

        func readingOrder(_ selected: [Line]) -> [Line] {
            guard hasColumns else { return selected }
            var result: [Line] = []
            var left: [Line] = []
            var right: [Line] = []
            func flushColumns() {
                result.append(contentsOf: left)
                result.append(contentsOf: right)
                left.removeAll(keepingCapacity: true)
                right.removeAll(keepingCapacity: true)
            }
            for line in selected.sorted(by: { first, second in
                let firstRow = (first.bounds.midY * 2).rounded()
                let secondRow = (second.bounds.midY * 2).rounded()
                return firstRow == secondRow ? first.bounds.minX < second.bounds.minX : firstRow > secondRow
            }) {
                switch region(for: line) {
                case .left: left.append(line)
                case .right: right.append(line)
                case .spanning:
                    flushColumns()
                    result.append(line)
                }
            }
            flushColumns()
            return result
        }

        func coversTextEdge(_ selected: Line, in printed: Line?, leading: Bool) -> Bool {
            guard let printed,
                  abs(selected.bounds.midY - printed.bounds.midY) < height * 0.5,
                  selected.textRanges.contains(where: { selectedRange in
                      printed.textRanges.contains { NSIntersectionRange(selectedRange, $0).length > 0 }
                  }) else { return false }
            let tolerance = height * 0.17
            return leading ? selected.bounds.minX <= printed.bounds.minX + tolerance
                : selected.bounds.maxX >= printed.bounds.maxX - tolerance
        }

        func removingDetachedEquationLabels(from selected: [Line]) -> [Line] {
            guard hasColumns, selected.contains(where: { $0.hasEquationNumber && !$0.hasProse && !$0.hasOperator }) else {
                return selected
            }
            let prose = selected.filter(\.hasProse)
            let left = prose.filter { region(for: $0) == .left }
            let right = prose.filter { region(for: $0) == .right }
            guard !left.isEmpty, !right.isEmpty else { return selected }
            // PDFKit can put an independently drawn equation number after the end of a column
            // in its text order. Keep it when the selection reaches its row or includes its formula.
            return selected.filter { label in
                guard label.text.first == "(", label.hasEquationNumber, !label.hasOperator, !label.hasProse else { return true }
                let side = region(for: label)
                let selectedColumn = side == .left ? left : right
                guard side != .spanning, let top = selectedColumn.map(\.bounds.midY).max(),
                      let bottom = selectedColumn.map(\.bounds.midY).min(),
                      label.bounds.midY > top + height * 2 || label.bounds.midY < bottom - height * 2 else { return true }
                func matchesFormula(_ other: Line) -> Bool {
                    other.hasOperator && !other.hasProse && region(for: other) == side
                        && abs(other.bounds.midY - label.bounds.midY) < height * 0.65
                }
                return selected.contains(where: matchesFormula) || !lines.contains(where: matchesFormula)
            }
        }

        func furnitureRanges(neighbors: [PageLayout]) -> [NSRange] {
            // Match selected fragments to whole printed lines by their source ranges.
            // A drag can select just part of a running title or one digit of a line number.
            let decoration = lines.filter { line in
                guard let margin = Self.margin(for: line, within: bounds), isolated(line) else { return false }
                if Self.decimalNumber(line.text) != nil, line.text == page.label, line.bounds.width < height * 3,
                   abs(line.bounds.midX - bounds.midX) < bounds.width * 0.12
                    || line.bounds.midX < bounds.minX + bounds.width * 0.16
                    || line.bounds.midX > bounds.maxX - bounds.width * 0.16 {
                    return true
                }
                return line.text.count <= 160 && neighbors.contains { neighbor in
                    neighbor.lines.contains { other in
                        Self.margin(for: other, within: neighbor.bounds) == margin && neighbor.isolated(other)
                            && Self.runningText(line.text, pageLabel: page.label)
                                == Self.runningText(other.text, pageLabel: neighbor.page.label)
                            && abs((line.bounds.midY - bounds.minY) - (other.bounds.midY - neighbor.bounds.minY)) < height
                            && abs((line.bounds.midX - bounds.minX) - (other.bounds.midX - neighbor.bounds.minX)) < height * 2
                    }
                }
            }
            return gutterRanges + decoration.flatMap(\.textRanges)
        }

        static func margin(for line: Line, within bounds: CGRect) -> VerticalMargin? {
            let inset = bounds.height * 0.082
            if line.bounds.midY > bounds.maxY - inset { return .top }
            if line.bounds.midY < bounds.minY + inset { return .bottom }
            return nil
        }

        private func isolated(_ line: Line) -> Bool {
            !lines.contains { other in
                other.hasProse && abs(other.bounds.minX - line.bounds.minX) < height * 2
                    && abs(other.bounds.midY - line.bounds.midY) > height * 0.55
                    && abs(other.bounds.midY - line.bounds.midY) < height * 1.65
            }
        }

        private static func runningText(_ text: String, pageLabel: String?) -> String {
            var words = text.split(whereSeparator: \.isWhitespace)
            if words.count > 1, words.last.map(String.init) == pageLabel { words.removeLast() }
            return words.joined(separator: " ").lowercased()
        }

        private static func decimalNumber(_ text: String) -> Int? {
            guard (1...4).contains(text.utf8.count), text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(text)
        }

        private struct GutterLabel {
            let range: NSRange
            let number: Int
            let row: CGFloat
            let anchor: CGFloat
            let rail: CGFloat?
        }

        private struct MergedNumber {
            let originalRange: NSRange
            let body: Line
            let label: GutterLabel
        }

        private static func mergedNumber(in line: Line, height: CGFloat) -> MergedNumber? {
            guard line.touchesNumber, line.textRanges.count == 1, let source = line.textRanges.first,
                  let attributed = line.selection.attributedString, attributed.length <= source.length else { return nil }
            let string = attributed.string as NSString
            let full = NSRange(location: 0, length: attributed.length)
            var fontSize: CGFloat = 0
            attributed.enumerateAttribute(.font, in: full) { font, _, _ in
                fontSize = max(fontSize, (font as? NSFont)?.pointSize ?? 0)
            }
            var match: MergedNumber?
            attributed.enumerateAttributes(in: full) { attributes, local, stop in
                guard local.location == 0 || NSMaxRange(local) == full.length,
                      let font = attributes[.font] as? NSFont, font.pointSize <= fontSize * 0.78,
                      abs((attributes[pdfBaselineOffset] as? NSNumber)?.doubleValue ?? 0) < fontSize * 0.08 else { return }
                let text = string.substring(with: local).trimmingCharacters(in: .whitespacesAndNewlines)
                guard let number = decimalNumber(text) else { return }
                let range = NSRange(location: source.location + local.location, length: local.length)
                let bodyRange = local.location == 0
                    ? NSRange(location: NSMaxRange(range), length: full.length - local.length)
                    : NSRange(location: source.location, length: local.location)
                let bodyText = local.location == 0 ? string.substring(from: NSMaxRange(local)) : string.substring(to: local.location)
                guard let bodySelection = line.page.selection(for: bodyRange),
                      let body = Line(selection: bodySelection), body.hasProse,
                      body.text == bodyText.trimmingCharacters(in: .whitespacesAndNewlines),
                      line.bounds.minX < body.bounds.minX - height * 0.55
                        || line.bounds.maxX > body.bounds.maxX + height * 0.55 else { return }
                let removed = local.location == 0 ? range
                    : NSRange(location: range.location, length: NSMaxRange(source) - range.location)
                match = MergedNumber(originalRange: source, body: body,
                                     label: GutterLabel(range: removed, number: number, row: body.bounds.midY,
                                                        anchor: body.bounds.midX, rail: nil))
                stop.pointee = true
            }
            return match
        }

        private static func regularOuterRails(in lines: [Line], beside prose: [Line], frame: CGRect, height: CGFloat) -> [NSRange] {
            guard let bodyLeft = prose.map(\.bounds.minX).min(), let bodyRight = prose.map(\.bounds.maxX).max() else { return [] }
            let detached = height * 0.7
            let outerWidth = frame.width * 0.14
            let leftLimit = min(bodyLeft - detached, frame.minX + outerWidth)
            let rightLimit = max(bodyRight + detached, frame.maxX - outerWidth)
            let labels = lines.compactMap { line -> (line: Line, value: Int)? in
                guard (3...4).contains(line.text.utf8.count), let value = decimalNumber(line.text),
                      line.bounds.width < height * 3 else { return nil }
                return (line, value)
            }

            // A review template can number a fixed vertical grid even through headings,
            // equations and blank space. Establish the rail from its own sequence and spacing.
            func ranges(in rail: [(line: Line, value: Int)]) -> [NSRange] {
                var found: [NSRange] = []
                var run: [(line: Line, value: Int)] = []
                func finishRun() {
                    if run.count >= 8 { found += run.flatMap { $0.line.textRanges } }
                    run.removeAll(keepingCapacity: true)
                }
                for label in rail.sorted(by: { $0.line.bounds.midY > $1.line.bounds.midY }) {
                    if let first = run.first, let previous = run.last {
                        let step = label.value - previous.value
                        let pitch = (previous.line.bounds.midY - label.line.bounds.midY) / CGFloat(max(step, 1))
                        let typicalPitch = run.count == 1 ? pitch
                            : (first.line.bounds.midY - previous.line.bounds.midY) / CGFloat(previous.value - first.value)
                        if !(1...3).contains(step) || !((height * 0.65)...(height * 2.4)).contains(pitch)
                            || abs(pitch - typicalPitch) > height * 0.15
                            || abs(label.line.bounds.midX - first.line.bounds.midX) > height * 0.35 {
                            finishRun()
                        }
                    }
                    run.append(label)
                }
                finishRun()
                return found
            }
            return ranges(in: labels.filter { $0.line.bounds.maxX < leftLimit })
                + ranges(in: labels.filter { $0.line.bounds.minX > rightLimit })
        }

        private static func gutterNumbers(
            in lines: [Line], beside prose: [Line], merged: [MergedNumber], divider: CGFloat?, height: CGFloat
        ) -> [NSRange] {
            let leftEdge = prose.map(\.bounds.minX).min() ?? 0
            let rightEdge = prose.map(\.bounds.maxX).max() ?? 0
            let standalone = lines.compactMap { line -> GutterLabel? in
                guard let number = decimalNumber(line.text), let range = line.textRanges.first,
                      line.textRanges.count == 1, line.bounds.width < height * 3 else { return nil }
                let row = prose.filter { abs($0.bounds.midY - line.bounds.midY) < height * 0.45 }
                guard !row.isEmpty, !row.contains(where: {
                    line.bounds.minX < $0.bounds.maxX && line.bounds.maxX > $0.bounds.minX
                }) else { return nil }
                let next = row.filter {
                    let offset = $0.bounds.minX - line.bounds.maxX
                    return offset > height * 0.42 && offset < height * 5
                }.min { $0.bounds.minX < $1.bounds.minX }
                let outerLeft = line.bounds.maxX < leftEdge - height * 0.45
                let outerRight = line.bounds.minX > rightEdge + height * 0.45
                let innerGutter = divider.map {
                    abs(line.bounds.midX - $0) < height * 2 && (next?.bounds.minX ?? 0) >= $0
                } ?? false
                guard (next != nil && (outerLeft || innerGutter)) || outerRight else { return nil }
                return GutterLabel(range: range, number: number, row: line.bounds.midY,
                                   anchor: next?.bounds.midX ?? line.bounds.midX, rail: line.bounds.midX)
            }
            let candidates = merged.map(\.label) + standalone
            // Three aligned, consecutively numbered rows distinguish margin labels from body numbers.
            func follows(_ before: GutterLabel, _ after: GutterLabel) -> Bool {
                let pitch = before.row - after.row
                let sameColumn = divider.map { (before.anchor < $0) == (after.anchor < $0) } ?? true
                let aligned = abs((before.rail ?? after.rail ?? 0) - (after.rail ?? before.rail ?? 0)) < height * 0.65
                return after.number == before.number + 1 && sameColumn && aligned
                    && pitch > height * 0.65 && pitch < height * 2.4
            }
            return candidates.filter { item in
                let before = candidates.first { follows($0, item) }
                let after = candidates.first { follows(item, $0) }
                if before != nil && after != nil { return true }
                if let before, candidates.contains(where: { follows($0, before) }) { return true }
                if let after, candidates.contains(where: { follows(after, $0) }) { return true }
                return false
            }.map(\.range)
        }

        private static func columnDivider(in prose: [Line], pageBounds: CGRect, height: CGFloat) -> CGFloat? {
            // Long, concurrent lines on opposite sides of the middle are stronger evidence
            // than the selected fragment's left edge, which may begin halfway through a line.
            let center = pageBounds.midX
            let long = prose.filter { $0.bounds.width >= pageBounds.width * 0.16 }
            let left = long.filter { $0.bounds.maxX <= center + height * 0.55 }
            let right = long.filter { $0.bounds.minX >= center - height * 0.55 }
            guard left.count >= 3, right.count >= 3,
                  let leftTop = left.map(\.bounds.midY).max(), let leftBottom = left.map(\.bounds.midY).min(),
                  let rightTop = right.map(\.bounds.midY).max(), let rightBottom = right.map(\.bounds.midY).min(),
                  min(leftTop, rightTop) - max(leftBottom, rightBottom) >= height * 1.8,
                  let leftEnd = left.map(\.bounds.maxX).max(), let rightStart = right.map(\.bounds.minX).min(),
                  rightStart - leftEnd >= height * 0.45 else { return nil }
            return (leftEnd + rightStart) / 2
        }
    }

    private static func continuesSentence(from previous: Line, to next: Line) -> Bool {
        guard previous.hasProse, next.hasProse, next.listItem == nil,
              let initial = next.text.first, let ending = previous.text.last,
              !".?!…”’。！？".contains(ending) else { return false }
        return initial.isLowercase || (initial.isLetter && ",-‐".contains(ending))
    }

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

    private static func appendPage(_ lines: [Line], continuingAt transitions: Set<Int>,
                                   spellings: Set<String>, to output: inout [Block]) {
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
        // PDFKit can return the terms above and below a fraction as separate lines.
        let math = formulaIndices(in: lines, height: height)
        guard let page = lines.first?.page else { return }
        let spacing = PDFWordSpacing(page: page)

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
                if !proseLines.isEmpty, !transitions.contains(index),
                   startsParagraph(line, after: lines[index - 1], height: height, gap: paragraphGap) {
                    flushProse()
                }
                let current = spacing.insertingSpaces(in: line.textWithScripts())
                if !spellings.isEmpty, let prior = proseLines.last, prior.last == "-" || prior.last == "‐" {
                    let left = prior.dropLast().reversed().prefix(while: \.isLetter).reversed()
                    let right = current.prefix(while: \.isLetter)
                    if left.count >= 2, right.count >= 2, right.first?.isLowercase == true,
                       spellings.contains((String(left) + right).lowercased()),
                       !spellings.contains((String(left) + "-" + right).lowercased()) {
                        proseLines[proseLines.count - 1] = String(prior.dropLast()) + current
                        index += 1
                        continue
                    }
                }
                proseLines.append(current)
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
