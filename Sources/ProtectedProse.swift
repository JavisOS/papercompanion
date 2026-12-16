import Foundation

/// Masks recognizable inline notation for translation and restores the PDF's text verbatim.
struct ProtectedProse {
    let text: String
    private let source: String
    private let listPrefix: String
    private let pieces: [Piece]
    private let formulas: [String]
    private let markerPattern: NSRegularExpression

    private enum Piece {
        case prose(String, leading: String, trailing: String)
        case literal(String)
    }

    private static let notationPattern = makeNotationPattern(alphabet: #"\p{L}"#)
    private static let displayNotationPattern = makeNotationPattern(alphabet: #"\p{Latin}\p{Greek}"#)

    private static func makeNotationPattern(alphabet: String) -> NSRegularExpression {
        let space = #"[\t\p{Zs}]*"#
        let letter = #"[A-Za-z\p{Greek}ℂℕℚℝℤ]"#
        let script = #"(?:[_^](?:\{[A-Za-z0-9\p{Greek}+−±\-]+\}|[A-Za-z0-9\p{Greek}]+)|[⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻₀-₉₊₋ᵢⱼₐₑₕₖₗₘₙₒₚᵣₛₜᵤᵥₓ]+)"#
        let variable = "\(letter)(?:\(script))*"
        let number = #"\d+(?:\.\d+)?"#
        let operand = "(?:\(variable)|\(number)|∞)"
        let binaryOperator = #"(?:[<>!=]=|[=+−\-×·÷*/<>≤≥≠≈≡±∓→←↦∈∉∝∪∩])"#
        let arguments = "\(operand)(?:\(space)\(binaryOperator)\(space)\(operand))*"
        // A lowercase letter followed by an uppercase one can be a PDF-flattened subscript.
        let functionName = "(?:\(variable)|[a-z][A-Z]|Beta|Gamma|sin|cos|tan|exp|log|ln|sqrt)"
        let function = "\(functionName)\\(\(space)\(arguments)(?:\(space)[,;]\(space)\(arguments))*\(space)\\)"
        let expression = "(?:\(function)|\\(\(space)\(arguments)\(space)\\)|\(operand))"
        let chain = "\(expression)(?:\(space)\(binaryOperator)\(space)\(expression))+"
        let strongSymbol = #"[\p{Greek}∞∫∑∏√∂∇ℂℕℚℝℤ]"#
        let notation = "\(chain)|\(function)|\(letter)(?:\(script))+|\(strongSymbol)|[b-z]"
        // Apostrophes are word constituents here to avoid masking letters in contractions.
        let wordCharacters = alphabet + #"\p{N}_'’"#
        return try! NSRegularExpression(pattern: "(?<![\(wordCharacters)])(?:\(notation))(?![\(wordCharacters)])")
    }

    static func notationRanges(in source: String) -> [NSRange] {
        let range = NSRange(source.startIndex..., in: source)
        return displayNotationPattern.matches(in: source, range: range).map(\.range)
    }

    init(_ source: String) {
        let body: String
        if let item = PDFSelectionLayout.listItem(in: source), !item.body.isEmpty {
            listPrefix = item.marker + " "
            body = item.body
        } else {
            listPrefix = ""
            body = source
        }
        let original = body as NSString
        let range = NSRange(location: 0, length: original.length)
        var prefix = "ZJ"
        var markers = Self.markers(prefix: prefix)
        while markers.firstMatch(in: body, range: range) != nil {
            prefix += "X"
            markers = Self.markers(prefix: prefix)
        }

        var masked = ""
        var literals: [String] = []
        var segments: [Piece] = []
        var cursor = 0
        for match in Self.notationPattern.matches(in: body, range: range) {
            let before = original.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            if !before.isEmpty {
                masked += before
                segments.append(Self.prosePiece(before))
            }
            let formula = original.substring(with: match.range)
            masked += "[[\(prefix)\(literals.count)]]"
            literals.append(formula)
            segments.append(.literal(formula))
            cursor = NSMaxRange(match.range)
        }
        let last = original.substring(from: cursor)
        if !last.isEmpty {
            masked += last
            segments.append(Self.prosePiece(last))
        }

        text = masked
        self.source = source
        pieces = segments
        formulas = literals
        markerPattern = markers
    }

    func restoringMath(in translation: String) -> String? {
        guard !formulas.isEmpty else { return displayParagraph(translation) }
        let result = NSMutableString(string: translation)
        let matches = markerPattern.matches(in: translation, range: NSRange(location: 0, length: result.length))
        guard matches.count == formulas.count else { return nil }
        var used: Set<Int> = []
        for match in matches.reversed() {
            let digits = result.substring(with: match.range(at: 1))
                .compactMap(\.wholeNumberValue)
                .map(String.init)
                .joined()
            guard let index = Int(digits), formulas.indices.contains(index), used.insert(index).inserted else { return nil }
            var literal = formulas[index]
            if let span = Range(match.range, in: translation) {
                let scalars = translation.unicodeScalars
                if scalars[..<span.lowerBound].last?.properties.isIdeographic == true { literal = " " + literal }
                if scalars[span.upperBound...].first?.properties.isIdeographic == true { literal += " " }
            }
            result.replaceCharacters(in: match.range, with: literal)
        }
        // Local translation can add a stray "[" before a reordered initial
        // placeholder. Never remove a bracket from a real interval or citation.
        if matches.first?.range.location == 1, let leading = translation.first, "[［".contains(leading),
           !source.contains(where: { "[［".contains($0) }),
           !result.substring(from: 1).contains(where: { "[]［］".contains($0) }) {
            result.deleteCharacters(in: NSRange(location: 0, length: 1))
        }
        return displayParagraph(result as String)
    }

    var fallbackFragments: [String] {
        pieces.compactMap { piece in
            if case .prose(let text, _, _) = piece { return text }
            return nil
        }
    }

    func stitching(_ translatedFragments: [String]) -> String {
        guard translatedFragments.count == fallbackFragments.count else { return source }
        var translations = translatedFragments.makeIterator()
        return displayParagraph(pieces.map { piece in
            switch piece {
            case .prose(let text, let leading, let trailing):
                return leading + (translations.next()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? text) + trailing
            case .literal(let literal):
                return literal
            }
        }.joined())
    }

    private func displayParagraph(_ body: String) -> String {
        guard !listPrefix.isEmpty else { return body }
        let body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if let item = PDFSelectionLayout.listItem(in: body), item.marker + " " == listPrefix {
            return listPrefix + item.body
        }
        return listPrefix + body
    }

    private static func prosePiece(_ source: String) -> Piece {
        guard source.rangeOfCharacter(from: .letters) != nil else { return .literal(source) }
        let leading = source.prefix(while: \.isWhitespace)
        let trailing = source.reversed().prefix(while: \.isWhitespace).reversed()
        return .prose(source.trimmingCharacters(in: .whitespacesAndNewlines),
                      leading: String(leading), trailing: String(trailing))
    }

    private static func markers(prefix: String) -> NSRegularExpression {
        let space = #"\s*"#
        let characters = prefix.map { letter -> String in
            let fullwidth = UnicodeScalar(letter.asciiValue.map { UInt32($0) + 0xFEE0 } ?? 0)
            return "[\(letter)\(fullwidth.map(String.init) ?? "")]"
        }.joined(separator: space)
        let open = #"[［\[]"#
        let close = #"[］\]]"#
        let digits = "([0-9０-９](?:\(space)[0-9０-９])*)"
        return try! NSRegularExpression(
            pattern: [open, open, characters, digits, close, close].joined(separator: space),
            options: .caseInsensitive
        )
    }
}
