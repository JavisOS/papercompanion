import CoreGraphics
import CoreText
import Foundation
import PDFKit

@main
struct CheckPDFSelection {
    static func main() {
        let document = makeFixture()
        let first = document.page(at: 0)!
        let second = document.page(at: 1)!
        let crossPage = document.selection(
            from: first, at: CGPoint(x: 321, y: 111),
            to: second, at: CGPoint(x: 215, y: 712)
        )!
        let raw = crossPage.string ?? ""
        precondition(raw.contains("left column"), "Native drag must include the next page's body")
        precondition(hasNumber("1", in: raw), "Native drag must include the page footer")
        for number in ["055", "061", "074"] {
            precondition(hasNumber(number, in: raw), "Native drag must cover gutter line \(number)")
        }

        let cleaned = prose(from: crossPage)
        precondition(cleaned.contains("right column") && cleaned.contains("left column"),
                     "Body text from both pages should remain")
        precondition(!hasNumber("1", in: cleaned), "The page footer should be removed")
        for number in 55...74 {
            let label = String(format: "%03d", number)
            precondition(!hasNumber(label, in: cleaned), "Gutter label \(label) survived cleanup")
        }

        let pageBody = second.selection(for: second.bounds(for: .cropBox))!
        let fullText = prose(from: pageBody)
        for number in ["121", "122", "123", "2027"] {
            precondition(hasNumber(number, in: fullText), "Body number \(number) must be preserved")
        }

        let secondText = (second.string ?? "") as NSString
        let onlyGutter = second.selection(for: secondText.range(of: "061"))!
        precondition(PDFSelectionLayout(selection: onlyGutter).blocks.isEmpty,
                     "A selection containing only a gutter label should have no output")
        print("PDF selection checks passed")
    }

    private static func makeFixture() -> PDFDocument {
        let data = NSMutableData()
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let drawing = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!
        let font = CTFontCreateWithName("TimesNewRomanPSMT" as CFString, 10, nil)

        func draw(_ text: String, x: CGFloat, y: CGFloat, gray: CGFloat = 0) {
            let attributes = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: CGColor(gray: gray, alpha: 1)
            ] as CFDictionary
            let value = CFAttributedStringCreate(nil, text as CFString, attributes)!
            drawing.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(value), drawing)
        }

        drawing.beginPDFPage(nil)
        draw("A body passage near the bottom of the right column", x: 320, y: 108)
        draw("continues after the page break in the next section.", x: 320, y: 96)
        draw("1", x: 302, y: 51)
        drawing.endPDFPage()

        drawing.beginPDFPage(nil)
        for index in 0..<20 {
            draw(String(format: "%03d", 55 + index), x: 26, y: CGFloat(710 - index * 12), gray: 0.7)
        }

        for index in 0..<20 {
            let y = CGFloat(710 - index * 12)
            if index == 0 {
                draw("The left column continues the discussion from the previous page.", x: 57, y: y)
            } else if (12...14).contains(index) {
                draw(String(109 + index), x: 57, y: y)
                draw("cases met the body inclusion criteria.", x: 101, y: y)
            } else if index == 15 {
                draw("2027 observations contributed to the dataset.", x: 57, y: y)
            } else if index < 4 || index > 10 {
                draw("A paragraph of body text describes the results.", x: 57, y: y)
            }
            // A running margin counter continues next to blank rows and shifted baselines.
            draw("This independent passage belongs to the other column.", x: 320, y: y - 6)
        }

        draw("2", x: 302, y: 51)
        drawing.endPDFPage()
        drawing.closePDF()
        return PDFDocument(data: data as Data)!
    }

    private static func prose(from selection: PDFSelection) -> String {
        PDFSelectionLayout(selection: selection).blocks.compactMap { block in
            if case .prose(let text) = block { return text }
            return nil
        }.joined(separator: "\n")
    }

    private static func hasNumber(_ value: String, in text: String) -> Bool {
        text.range(of: "(?<![0-9])" + value + "(?![0-9])", options: .regularExpression) != nil
    }
}
