import CoreGraphics
import Foundation
import PDFKit

/// PDFKit sometimes absorbs a TeX word space into the two surrounding
/// character bounds, even returning the same substitute font for both.
/// Use the page's own text positioning as evidence, never guess from spelling.
struct PDFWordSpacing {
    private let splits: [String: Int]
    private static let token = try! NSRegularExpression(pattern: #"\b[A-Za-z]{3,}\b"#)

    init(page: PDFPage) {
        guard let pdf = page.pageRef, let table = CGPDFOperatorTableCreate() else {
            splits = [:]
            return
        }
        defer { CGPDFOperatorTableRelease(table) }
        let stream = CGPDFContentStreamCreateWithPage(pdf)
        defer { CGPDFContentStreamRelease(stream) }
        let reset: CGPDFOperatorCallback = { scanner, info in
            guard let state = info?.assumingMemoryBound(to: Scan.self),
                  state.pointee.consume(1, scanner) else { return }
            state.pointee.move(to: nil)
        }
        for op in ["ET", "T*", "'", "\"", "Q", "q", "cm", "Do", "Ts", "Tz", "Tc"] {
            CGPDFOperatorTableSetCallback(table, op, reset)
        }
        CGPDFOperatorTableSetCallback(table, "BT") { scanner, info in
            guard let state = info?.assumingMemoryBound(to: Scan.self),
                  state.pointee.consume(1, scanner) else { return }
            state.pointee.move(to: nil)
            state.pointee.move(to: .identity)
        }
        CGPDFOperatorTableSetCallback(table, "Tm") { scanner, info in
            info?.assumingMemoryBound(to: Scan.self).pointee.position(scanner, relative: false)
        }
        for op in ["Td", "TD"] {
            CGPDFOperatorTableSetCallback(table, op) { scanner, info in
                info?.assumingMemoryBound(to: Scan.self).pointee.position(scanner, relative: true)
            }
        }
        CGPDFOperatorTableSetCallback(table, "Tf") { scanner, info in
            var name: UnsafePointer<CChar>?
            var size: CGPDFReal = 0
            guard let state = info?.assumingMemoryBound(to: Scan.self),
                  state.pointee.consume(1, scanner), CGPDFScannerPopNumber(scanner, &size),
                  CGPDFScannerPopName(scanner, &name), let name else { return }
            state.pointee.font = String(cString: name)
            state.pointee.size = size
        }
        CGPDFOperatorTableSetCallback(table, "Tj") { scanner, info in
            var string: CGPDFStringRef?
            if let info, CGPDFScannerPopString(scanner, &string), let string {
                info.assumingMemoryBound(to: Scan.self).pointee.read(string, scanner)
            }
        }
        CGPDFOperatorTableSetCallback(table, "TJ") { scanner, info in
            var array: CGPDFArrayRef?
            if let info, CGPDFScannerPopArray(scanner, &array), let array {
                info.assumingMemoryBound(to: Scan.self).pointee.read(array, scanner)
            }
        }
        var state = Scan()
        let success = withUnsafeMutablePointer(to: &state) { pointer in
            let scanner = CGPDFScannerCreate(stream, table, pointer)
            defer { CGPDFScannerRelease(scanner) }
            return CGPDFScannerScan(scanner)
        }
        state.reset()
        splits = success && state.remaining >= 0 ? state.candidates.filter { !state.intact.contains($0.key) } : [:]
    }

    func insertingSpaces(in text: String) -> String {
        guard !splits.isEmpty else { return text }
        let source = text as NSString
        let matches = Self.token.matches(in: text, range: NSRange(location: 0, length: source.length))
        let result = NSMutableString(string: text)
        for match in matches.reversed() {
            if let offset = splits[source.substring(with: match.range)] {
                result.insert(" ", at: match.range.location + offset)
            }
        }
        return result as String
    }

    private struct Scan {
        // Bound work on dense pages. Partial scans cannot rule out a matching
        // intact word elsewhere on the page, so discard all their hints.
        var remaining = 65_536
        var font = ""
        var size: CGFloat = 0
        var candidates: [String: Int] = [:]
        var intact: Set<String> = []
        private var previous: (word: String, font: String)?
        private var bytes: [UInt8] = []
        private var wordFont = ""
        private var line: CGAffineTransform?
        private var atOrigin = false
        private var letterEnd: (x: CGFloat, y: CGFloat, em: CGFloat)?

        // TeX with font expansion can place the math and the next word
        // independently, using a new text matrix instead of a TJ advance.
        mutating func position(_ scanner: CGPDFScannerRef, relative: Bool) {
            guard consume(1, scanner) else { return }
            var m = CGAffineTransform.identity
            guard CGPDFScannerPopNumber(scanner, &m.ty), CGPDFScannerPopNumber(scanner, &m.tx) else {
                move(to: nil)
                return
            }
            if relative {
                move(to: line?.translatedBy(x: m.tx, y: m.ty))
            } else if CGPDFScannerPopNumber(scanner, &m.d), CGPDFScannerPopNumber(scanner, &m.c),
                      CGPDFScannerPopNumber(scanner, &m.b), CGPDFScannerPopNumber(scanner, &m.a),
                      m.b == 0, m.c == 0, m.a > 0, m.d > 0 {
                move(to: m)
            } else {
                move(to: nil)
            }
        }

        mutating func move(to next: CGAffineTransform?) {
            let end = letterEnd
            line = next
            atOrigin = next != nil
            letterEnd = nil
            guard let end, let next, abs(next.ty - end.y) < end.em * 0.05,
                  (0.10...0.70).contains((next.tx - end.x) / end.em) else {
                reset()
                return
            }
            // finishWord still requires a font change and an unambiguous spelling.
            finishWord()
        }

        private func advance(of byte: UInt8, _ scanner: CGPDFScannerRef) -> CGFloat? {
            let stream = CGPDFScannerGetContentStream(scanner)
            var dictionary: CGPDFDictionaryRef?
            var widths: CGPDFArrayRef?
            var first: CGPDFInteger = 0
            var width: CGPDFReal = 0
            guard let resource = CGPDFContentStreamGetResource(stream, "Font", font),
                  CGPDFObjectGetValue(resource, .dictionary, &dictionary), let dictionary,
                  CGPDFDictionaryGetInteger(dictionary, "FirstChar", &first), (0...Int(byte)).contains(first),
                  CGPDFDictionaryGetArray(dictionary, "Widths", &widths), let widths,
                  Int(byte) - first < CGPDFArrayGetCount(widths),
                  CGPDFArrayGetNumber(widths, Int(byte) - first, &width), width > 0 else { return nil }
            return width / 1000
        }

        mutating func consume(_ count: Int, _ scanner: CGPDFScannerRef) -> Bool {
            guard count <= remaining else {
                remaining = -1
                CGPDFScannerStop(scanner)
                return false
            }
            remaining -= count
            return true
        }

        mutating func read(_ array: CGPDFArrayRef, _ scanner: CGPDFScannerRef) {
            guard consume(CGPDFArrayGetCount(array) + 1, scanner) else { return }
            for i in 0..<CGPDFArrayGetCount(array) {
                var string: CGPDFStringRef?
                var shift: CGPDFReal = 0
                if CGPDFArrayGetString(array, i, &string), let string {
                    read(string, scanner)
                    if remaining < 0 { return }
                } else if CGPDFArrayGetNumber(array, i, &shift), shift != 0 {
                    atOrigin = false
                    letterEnd = nil
                    // TJ advances are negative thousandths of an em. Ignore
                    // ordinary kerning and keep only space-sized advances.
                    if shift <= -100 { finishWord() }
                }
            }
        }

        mutating func read(_ string: CGPDFStringRef, _ scanner: CGPDFScannerRef) {
            guard consume(CGPDFStringGetLength(string) + 1, scanner),
                  let ptr = CGPDFStringGetBytePtr(string) else { return }
            letterEnd = nil
            if atOrigin, let line, size > 0, CGPDFStringGetLength(string) == 1,
               (65...90).contains(ptr[0]) || (97...122).contains(ptr[0]),
               let advance = advance(of: ptr[0], scanner) {
                let em = size * line.a
                letterEnd = (line.tx + advance * em, line.ty, em)
            }
            atOrigin = false
            for byte in UnsafeBufferPointer(start: ptr, count: CGPDFStringGetLength(string)) {
                if (65...90).contains(byte) || (97...122).contains(byte) {
                    if bytes.isEmpty { wordFont = font }
                    bytes.append(byte)
                } else if byte == 32 {
                    finishWord()
                } else {
                    reset()
                }
            }
        }

        mutating func reset() {
            finishWord()
            previous = nil
        }

        private mutating func finishWord() {
            guard !bytes.isEmpty else { return }
            let word = String(decoding: bytes, as: UTF8.self)
            if bytes.count >= 3 { intact.insert(word) }
            if let previous, !previous.font.isEmpty, !wordFont.isEmpty, previous.font != wordFont,
               (previous.word.count == 1) != (bytes.count == 1) {
                let joined = previous.word + word
                let offset = previous.word.count
                if let existing = candidates[joined], existing != offset {
                    intact.insert(joined)
                } else {
                    candidates[joined] = offset
                }
            }
            previous = (word, wordFont)
            bytes.removeAll(keepingCapacity: true)
        }
    }
}
