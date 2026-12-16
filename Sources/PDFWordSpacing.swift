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
            state.pointee.reset()
        }
        for op in ["BT", "ET", "Td", "TD", "Tm", "T*", "'", "\"", "Q", "Do"] {
            CGPDFOperatorTableSetCallback(table, op, reset)
        }
        CGPDFOperatorTableSetCallback(table, "Tf") { scanner, info in
            var name: UnsafePointer<CChar>?
            var size: CGPDFReal = 0
            guard let state = info?.assumingMemoryBound(to: Scan.self),
                  state.pointee.consume(1, scanner), CGPDFScannerPopNumber(scanner, &size),
                  CGPDFScannerPopName(scanner, &name), let name else { return }
            state.pointee.font = String(cString: name)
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
        var candidates: [String: Int] = [:]
        var intact: Set<String> = []
        private var previous: (word: String, font: String)?
        private var bytes: [UInt8] = []
        private var wordFont = ""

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
                } else if CGPDFArrayGetNumber(array, i, &shift), shift <= -100 {
                    // TJ advances are negative thousandths of an em. Ignore
                    // ordinary kerning and keep only space-sized advances.
                    finishWord()
                }
            }
        }

        mutating func read(_ string: CGPDFStringRef, _ scanner: CGPDFScannerRef) {
            guard consume(CGPDFStringGetLength(string) + 1, scanner),
                  let ptr = CGPDFStringGetBytePtr(string) else { return }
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
