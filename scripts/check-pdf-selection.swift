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
        checkInlineVariables()
        checkPositionedVariables()
        checkWrappedWords()
        print("PDF selection checks passed")
    }

    private static func checkInlineVariables() {
        // Different PDFKit versions infer spaces at different glyph distances.
        for gap in [120, 180] {
            let document = makeVariableFixture(gap: gap)
            let page = document.page(at: 0)!
            let selection = page.selection(for: page.bounds(for: .cropBox))!
            let first = prose(from: selection.selectionsByLine()[0])
            precondition(first == "k errors in t steps.", "Missing or doubled variable spacing: \(first)")
            let protected = ProtectedProse(first)
            precondition(protected.text == "[[ZJ0]] errors in [[ZJ1]] steps.")
            precondition(protected.restoringMath(in: "[[ZJ1]] 步中出现 [[ZJ0]] 次错误。") == "t 步中出现 k 次错误。")
            precondition(protected.restoringMath(in: "[[[ZJ1]]步中的[[ZJ0]]次错误。") == "t 步中的 k 次错误。")
            precondition(protected.restoringMath(in: "[[[ZJ1]]]步中的[[ZJ0]]次错误。") == "[t]步中的 k 次错误。")

            let full = prose(from: selection)
            precondition(full.contains("k errors in t steps.") && full.contains("Compare x rather than a constant."),
                         "Lost word boundaries in a multi-line selection: \(full)")
            precondition(full.contains("kernels and text.") && full.contains("k-fold trials with keys and trends."),
                         "A font change without extra spacing must not split words: \(full)")
        }
    }

    private static func makeVariableFixture(gap: Int) -> PDFDocument {
        // Use explicit TJ offsets so PDFKit sees a visual gap without a space character.
        variablePDF("""
        BT
        60 700 Td /I 10 Tf (k) Tj /R 10 Tf [-\(gap) (errors in)] TJ
        /I 10 Tf [-250 (t)] TJ /R 10 Tf [-\(gap) (steps.)] TJ
        0 -12 Td /R 10 Tf (Compare) Tj /I 10 Tf [-250 (x)] TJ /R 10 Tf [-\(gap) (rather than a constant.)] TJ
        0 -12 Td /I 10 Tf (k) Tj /R 10 Tf (ernels and text.) Tj
        0 -12 Td /I 10 Tf (k) Tj /R 10 Tf (-fold trials with keys and trends.) Tj
        ET
        """)
    }

    private static func checkPositionedVariables() {
        // TeX can place adjacent runs with independent text matrices. The k
        // and x glyphs advance 4.44 pt, leaving a 1.20 pt gap before prose.
        let document = variablePDF("""
        BT
        /I 10 Tf 1 0 0 1 60 700 Tm [(k)] TJ /R 10 Tf 0.98 0 0 1 65.64 700 Tm [(errors in)] TJ
        /I 10 Tf [-250 (t)] TJ /R 10 Tf [-120 (steps.)] TJ
        /I 10 Tf 1 0 0 1 60 688 Tm [(x)] TJ /R 10 Tf 1.007 0 0 1 65.64 688 Tm [(rather)-247(than a constant.)] TJ
        /I 10 Tf 1 0 0 1 60 676 Tm (k) Tj /R 10 Tf 1 0 0 1 64.44 676 Tm (ernels stay joined.) Tj
        /I 10 Tf 1 0 0 1 60 664 Tm (t) Tj /R 10 Tf 1 0 0 1 63.98 652 Tm (rail lines.) Tj
        ET
        """)
        let page = document.page(at: 0)!
        let selection = page.selection(for: page.bounds(for: .cropBox))!
        let full = prose(from: selection)
        precondition(full.contains("k errors in t steps.") && full.contains("x rather than a constant."),
                     "Lost spaces between positioned runs: \(full)")
        precondition(full.contains("kernels stay joined."), "Font change split a word: \(full)")
        let spacing = PDFWordSpacing(page: page)
        precondition(spacing.insertingSpaces(in: "trail") == "trail", "A new baseline must break the candidate pair")
        let first = prose(from: selection.selectionsByLine()[0])
        precondition(ProtectedProse(first).text == "[[ZJ0]] errors in [[ZJ1]] steps.")
    }

    private static func checkWrappedWords() {
        let document = variablePDF("""
        BT /R 10 Tf 60 700 Td (We expect a measure-) Tj
        0 -12 Td (ment from a well-) Tj
        0 -12 Td (known instrument.) Tj
        0 -12 Td (Two spellings of data-) Tj
        0 -12 Td (base occur in this example.) Tj ET
        """)
        let reference = variablePDF("BT /R 10 Tf 60 700 Td (Measurement database data-base) Tj ET")
        document.insert(reference.page(at: 0)!, at: 1)
        let page = document.page(at: 0)!
        let selection = page.selection(for: page.bounds(for: .cropBox))!
        let text = prose(from: selection)
        precondition(text.contains("measurement from a well-known instrument."), text)
        precondition(text.contains("data-base occur"), text)
    }

    private static func variablePDF(_ content: String) -> PDFDocument {
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /I 4 0 R /R 5 0 R >> >> /Contents 6 0 R >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Italic /FirstChar 107 /LastChar 120 "
                + "/Widths [444 278 722 500 500 500 500 389 389 278 500 444 667 444] >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman >>",
            "<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream"
        ]
        var pdf = "%PDF-1.4\n"
        var xref = "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for (i, object) in objects.enumerated() {
            xref += String(format: "%010d 00000 n \n", pdf.utf8.count)
            pdf += "\(i + 1) 0 obj\n\(object)\nendobj\n"
        }
        pdf += "\(xref)trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(pdf.utf8.count)\n%%EOF\n"
        return PDFDocument(data: Data(pdf.utf8))!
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
