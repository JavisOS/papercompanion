import AppKit
import CoreText
import PDFKit

enum PDFEquation {
    struct Equation: Equatable {
        let latex: String
        let number: String?
    }

    static func latex(for formula: PDFSelectionLayout.Formula) -> Equation? {
        guard formula.page.rotation == 0, formula.text.utf16.count <= 180,
              let selected = formula.page.selection(for: formula.bounds) else { return nil }
        let lines = selected.selectionsByLine()
        let original = formula.text.split(whereSeparator: \.isNewline).map(String.init)
        guard (1...3).contains(lines.count), lines.count == original.count else { return nil }
        var rows: [Row] = []
        for (line, expected) in zip(lines, original) {
            guard let row = Row(selection: line, page: formula.page, expected: expected) else { return nil }
            rows.append(row)
        }
        guard let size = rows.flatMap(\.glyphs).map(\.size).max(), size > 0 else { return nil }

        if rows.count == 1 {
            let (body, number) = separateNumber(rows[0].glyphs, size: size)
            guard isComplete(body), let latex = encode(body, size: size) else { return nil }
            return Equation(latex: latex, number: number)
        }
        let last = rows[rows.count - 1]
        let above = Array(rows.dropLast())
        let left = above.flatMap(\.glyphs)
        let (body, separateTag) = separateNumber(left + last.glyphs, size: size)
        if let separateTag, body.count == left.count,
           last.bounds.minX - (above.map(\.bounds.maxX).max() ?? last.bounds.minX) >= size * 0.85,
           abs(last.bounds.midY - above.map(\.bounds.midY).reduce(0, +) / CGFloat(above.count)) <= size * 0.55 {
            if above.count == 1, isComplete(body), let latex = encode(body, size: size) {
                return Equation(latex: latex, number: separateTag)
            }
            if let equation = fraction(above, size: size, on: formula.page), equation.number == nil {
                return Equation(latex: equation.latex, number: separateTag)
            }
            return nil
        }
        return fraction(rows, size: size, on: formula.page)
    }

    private struct Glyph {
        let char: Character
        let bounds: CGRect
        let size: CGFloat
        let offset: CGFloat
    }

    private struct Row {
        let glyphs: [Glyph]
        let bounds: CGRect

        init?(selection: PDFSelection, page: PDFPage, expected: String) {
            guard selection.numberOfTextRanges(on: page) == 1,
                  let attributed = selection.attributedString,
                  attributed.string.trimmingCharacters(in: .whitespaces) == expected else { return nil }
            let range = selection.range(at: 0, on: page)
            guard range.location != NSNotFound, range.length >= attributed.length else { return nil }

            // PDFKit's range selection supplies consistent x coordinates even when characterBounds
            // uses indices that do not include the whitespace present in the selected string.
            var values: [Glyph] = []
            var offset = 0
            for char in attributed.string {
                let length = String(char).utf16.count
                defer { offset += length }
                guard !char.isWhitespace else { continue }
                let span = NSRange(location: range.location + offset, length: length)
                guard let character = page.selection(for: span),
                      character.string == String(char),
                      let font = attributed.attribute(.font, at: offset, effectiveRange: nil) as? NSFont else { return nil }
                let bounds = character.bounds(for: page)
                guard !bounds.isEmpty, !bounds.isInfinite else { return nil }
                let baseline = attributed.attribute(baselineOffset, at: offset, effectiveRange: nil) as? NSNumber
                values.append(Glyph(char: char, bounds: bounds, size: font.pointSize, offset: CGFloat(baseline?.doubleValue ?? 0)))
            }
            guard !values.isEmpty else { return nil }
            glyphs = values
            bounds = selection.bounds(for: page)
        }
    }

    private static let baselineOffset = NSAttributedString.Key(kCTBaselineOffsetAttributeName as String)
    private static let numberPattern = try! NSRegularExpression(pattern: #"\(([0-9]+(?:\.[0-9]+)*[a-z]?)\)$"#)
    private static let trailingOperators: Set<Character> = ["=", "+", "-", "−", "/", "<", ">", "≤", "≥", "≈", "≠", "×", "÷", "→"]

    private static func separateNumber(_ glyphs: [Glyph], size: CGFloat) -> ([Glyph], String?) {
        let text = String(glyphs.map(\.char))
        let range = NSRange(text.startIndex..., in: text)
        guard let match = numberPattern.firstMatch(in: text, range: range),
              let tag = Range(match.range(at: 1), in: text),
              let start = Range(match.range, in: text)?.lowerBound else { return (glyphs, nil) }
        let index = text.distance(from: text.startIndex, to: start)
        guard index > 0,
              glyphs[index].bounds.minX - glyphs[index - 1].bounds.maxX >= size * 0.85,
              glyphs[index...].allSatisfy({ abs($0.offset) < size * 0.12 }) else { return (glyphs, nil) }
        return (Array(glyphs[..<index]), String(text[tag]))
    }

    private static func fraction(_ rows: [Row], size: CGFloat, on page: PDFPage) -> Equation? {
        guard rows.count == 2 else { return nil }
        let upper = rows[0].glyphs.filter { $0.offset > size * 0.3 }
        let lower = rows[1].glyphs.filter { $0.offset < -size * 0.3 }
        guard let up = band(upper, size: size), let down = band(lower, size: size),
              rows[0].bounds.minY > rows[1].bounds.minY,
              abs(up.midX - down.midX) < max(up.width, down.width) * 0.26,
              abs(rows[0].bounds.minY - (rows[1].bounds.minY - lower[0].offset)) < size * 0.2,
              isComplete(upper), isComplete(lower),
              let numerator = encode(upper, size: size, allowScripts: false),
              let denominator = encode(lower, size: size, allowScripts: false) else { return nil }

        let span = up.union(down)
        let surrounding = (rows[0].glyphs.filter { $0.offset <= size * 0.3 }
            + rows[1].glyphs.filter { $0.offset >= -size * 0.3 }).sorted { $0.bounds.minX < $1.bounds.minX }
        guard surrounding.allSatisfy({ abs($0.offset) < size * 0.12 }) else { return nil }
        let (body, number) = separateNumber(surrounding, size: size)
        let before = body.filter { $0.bounds.maxX <= span.minX + size * 0.15 }
        let after = body.filter { $0.bounds.minX >= span.maxX - size * 0.15 }
        guard before.count + after.count == body.count,
              let prefix = encode(before, size: size),
              let suffix = encode(after, size: size),
              hasFractionBar(page: page, span: span, floor: rows[0].bounds.minY, size: size) else { return nil }
        return Equation(latex: prefix + "\\frac{" + numerator + "}{" + denominator + "}" + suffix, number: number)
    }

    private static func band(_ glyphs: [Glyph], size: CGFloat) -> CGRect? {
        guard let first = glyphs.first,
              glyphs.allSatisfy({ abs($0.offset - first.offset) <= size * 0.12 && $0.size >= size * 0.86 }) else {
            return nil
        }
        return glyphs.dropFirst().reduce(first.bounds) { $0.union($1.bounds) }
    }

    private static func hasFractionBar(page: PDFPage, span: CGRect, floor: CGFloat, size: CGFloat) -> Bool {
        let rect = CGRect(x: span.minX, y: floor + size * 0.15, width: span.width, height: size * 0.5)
        let scale: CGFloat = 6
        guard (1.5...330).contains(rect.width), (0.3...41).contains(rect.height) else { return false }
        let width = Int(ceil(rect.width * scale))
        let height = Int(ceil(rect.height * scale))
        guard (10...2000).contains(width), (2...250).contains(height),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = context.data else { return false }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -rect.minX, y: -rect.minY)
        page.draw(with: .cropBox, to: context)

        let pixels = data.assumingMemoryBound(to: UInt8.self)
        let requiredWidth = max(10, Int(CGFloat(width) * 0.75))
        for y in 0..<height {
            var run = 0
            for x in 0..<width {
                run = pixels[y * context.bytesPerRow + x] < 130 ? run + 1 : 0
                if run >= requiredWidth { return true }
            }
        }
        return false
    }

    private static func isComplete(_ glyphs: [Glyph]) -> Bool {
        guard let last = glyphs.last?.char, !trailingOperators.contains(last) else { return false }
        var stack: [Character] = []
        for glyph in glyphs {
            switch glyph.char {
            case "(", "[": stack.append(glyph.char)
            case ")": guard stack.popLast() == "(" else { return false }
            case "]": guard stack.popLast() == "[" else { return false }
            default: break
            }
        }
        return stack.isEmpty
    }

    private static func encode(_ glyphs: [Glyph], size: CGFloat, allowScripts: Bool = true) -> String? {
        var tokens: [String] = []
        var index = 0
        while index < glyphs.count {
            let glyph = glyphs[index]
            guard let value = symbol(glyph.char) else { return nil }
            if allowScripts, abs(glyph.offset) > size * 0.08, glyph.size < size * 0.86 {
                guard index > 0, glyph.bounds.minX - glyphs[index - 1].bounds.maxX < size * 0.36 else { return nil }
                let raised = glyph.offset > 0
                var group: [String] = []
                while index < glyphs.count {
                    let script = glyphs[index]
                    guard script.size < size * 0.86, abs(script.offset) > size * 0.08,
                          (script.offset > 0) == raised,
                          let symbol = symbol(script.char) else { break }
                    group.append(symbol)
                    index += 1
                }
                tokens.append((raised ? "^{" : "_{") + joined(group) + "}")
            } else {
                if allowScripts, abs(glyph.offset) > size * 0.25 { return nil }
                tokens.append(value)
                index += 1
            }
        }
        return joined(tokens)
    }

    private static func joined(_ tokens: [String]) -> String {
        var output = ""
        var endsWithCommand = false
        for token in tokens {
            if endsWithCommand, token.first?.isASCII == true, token.first?.isLetter == true { output += " " }
            output += token
            endsWithCommand = token.hasPrefix("\\") && token.dropFirst().allSatisfy(\.isLetter)
        }
        return output
    }

    private static func symbol(_ char: Character) -> String? {
        if char.isASCII, char.isLetter || char.isNumber || "=+-<>/()[]|,.;:!".contains(char) {
            return String(char)
        }
        return commands[char]
    }

    private static let commands: [Character: String] = [
        "α": "\\alpha", "β": "\\beta", "γ": "\\gamma", "δ": "\\delta", "ε": "\\varepsilon",
        "ζ": "\\zeta", "η": "\\eta", "θ": "\\theta", "ι": "\\iota", "κ": "\\kappa",
        "λ": "\\lambda", "μ": "\\mu", "ν": "\\nu", "ξ": "\\xi", "ο": "o", "π": "\\pi",
        "ρ": "\\rho", "σ": "\\sigma", "τ": "\\tau", "υ": "\\upsilon", "φ": "\\varphi",
        "χ": "\\chi", "ψ": "\\psi", "ω": "\\omega", "Γ": "\\Gamma", "Δ": "\\Delta",
        "Θ": "\\Theta", "Λ": "\\Lambda", "Ξ": "\\Xi", "Π": "\\Pi", "Σ": "\\Sigma",
        "Φ": "\\Phi", "Ψ": "\\Psi", "Ω": "\\Omega", "ϵ": "\\epsilon", "ϕ": "\\phi",
        "−": "-", "±": "\\pm", "∓": "\\mp", "×": "\\times", "÷": "\\div", "·": "\\cdot",
        "≤": "\\le", "≥": "\\ge", "≠": "\\ne", "≈": "\\approx", "≡": "\\equiv",
        "→": "\\to", "←": "\\leftarrow", "↔": "\\leftrightarrow", "∞": "\\infty",
        "∈": "\\in", "∉": "\\notin", "⊂": "\\subset", "⊆": "\\subseteq", "′": "'", "″": "''"
    ]
}
