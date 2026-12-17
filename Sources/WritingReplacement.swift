import AppKit
import Foundation

/// One explicit selection in one revision. A fresh range at the same offsets in a
/// different project, file or revision cannot receive a pending translation.
struct WritingTarget: Equatable {
    let session: UUID
    let revision: Int
    let file: URL
    let range: NSRange
    let original: String
    let line: Int
    let column: Int
    let context: String
    let fragments: [String]
    let template: String

    var replacesText: Bool { range.length != 0 }

    init?(session: UUID, revision: Int, file: URL, text: String, range: NSRange) {
        guard ["tex", "ltx"].contains(file.pathExtension.lowercased()),
              let indices = Range(range, in: text) else { return nil }
        let selected = String(text[indices])
        // Only intact, recognized atoms may cross the prose boundary. Check
        // the enclosing environment separately from those balanced atoms.
        guard selected.isEmpty || !selected.allSatisfy(\.isWhitespace),
              !text[..<indices.lowerBound].hasSuffix("\\"),
              let parts = WritingPassage.protectedParts(in: selected),
              WritingPassage.isProse(NSRange(location: range.location, length: parts.isEmpty ? range.length : 0),
                                     in: text, manual: true) else { return nil }
        fragments = parts.map { (selected as NSString).substring(with: $0) }
        let draft = NSMutableString(string: selected)
        for (index, part) in parts.enumerated().reversed() {
            draft.replaceCharacters(in: part, with: Self.marker(index))
        }
        guard parts.isEmpty || (draft as String).contains(where: \.isLetter) else { return nil }
        template = (draft as String).replacingOccurrences(of: #"\\([%&#$_])"#, with: "$1", options: .regularExpression)
        self.session = session
        self.revision = revision
        self.file = file
        self.range = range
        original = selected
        let string = text as NSString
        let cursor = SourceCursor(in: string, at: range.location)
        line = cursor.line
        column = cursor.column
        if range.length == 0 {
            context = String(text[..<indices.lowerBound].suffix(24)) + "▏" + String(text[indices.upperBound...].prefix(24))
        } else {
            context = selected
        }
    }

    static func marker(_ index: Int) -> String { "[[\(index + 1)]]" }

    private static let markers = try! NSRegularExpression(pattern: #"\[\[([1-9][0-9]*)\]\]"#)

    func markerProblem(in english: String) -> String? {
        guard !fragments.isEmpty || english.contains("[[") || english.contains("]]") else { return nil }
        let text = english as NSString
        let range = NSRange(location: 0, length: text.length)
        let prose = Self.markers.stringByReplacingMatches(in: english, range: range, withTemplate: "")
        guard !prose.contains("[["), !prose.contains("]]") else { return "请检查英文中的标记格式，如 [[1]]。" }
        var seen = Set<Int>()
        for match in Self.markers.matches(in: english, range: range) {
            guard let number = Int(text.substring(with: match.range(at: 1))), number <= fragments.count else {
                return "英文中有不属于当前选区的标记。"
            }
            guard seen.insert(number).inserted else { return "英文中 [[\(number)]] 重复了。" }
        }
        if let missing = fragments.indices.first(where: { !seen.contains($0 + 1) }) {
            return "英文缺少 \(Self.marker(missing))，点「公式与引用」补入。"
        }
        return prose.contains(where: \.isLetter) ? nil : "请补充英文正文。"
    }

    func replacement(for english: String, in source: String) -> String {
        guard markerProblem(in: english) == nil else { return "" }
        var clean = english.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if source.contains("\r\n") { clean = clean.replacingOccurrences(of: "\n", with: "\r\n") }
        var escaped = ""
        for character in clean.unicodeScalars {
            switch character {
            case "%", "&", "$", "#", "_", "{", "}": escaped += "\\" + String(character)
            case "\\": escaped += #"\textbackslash{}"#
            case "~": escaped += #"\textasciitilde{}"#
            case "^": escaped += #"\textasciicircum{}"#
            default: escaped.unicodeScalars.append(character)
            }
        }
        guard !escaped.isEmpty else { return "" }
        if !fragments.isEmpty {
            // Escape all user/model text first. Only the original file can
            // contribute unescaped TeX, once per validated placeholder.
            let result = NSMutableString(string: escaped)
            let all = NSRange(location: 0, length: result.length)
            for match in Self.markers.matches(in: escaped, range: all).reversed() {
                guard let n = Int(result.substring(with: match.range(at: 1))), fragments.indices.contains(n - 1) else { return "" }
                result.replaceCharacters(in: match.range, with: fragments[n - 1])
            }
            escaped = result as String
        }
        if replacesText && !original.allSatisfy(\.isWhitespace) {
            let start = original.prefix(while: \.isWhitespace)
            let end = original.reversed().prefix(while: \.isWhitespace).reversed()
            return String(start) + escaped + String(end)
        }
        // When inserting a sentence between English words, keep it from
        // running into the surrounding text. Do not move existing punctuation.
        if !replacesText, let indices = Range(range, in: source) {
            let left = source[..<indices.lowerBound].last
            let right = source[indices.upperBound...].first
            if let left, left.isLetter || left.isNumber || ".!?,:;)".contains(left),
               let first = clean.first, first.isLetter || first.isNumber {
                escaped = " " + escaped
            }
            if let right, right.isLetter || right.isNumber,
               let last = clean.last, last.isLetter || last.isNumber || ".!?,:;)".contains(last) {
                escaped += " "
            }
        }
        return escaped
    }
}

@MainActor
final class WritingEditorConnection {
    weak var editor: NSTextView?
    var file: URL?

    func replace(_ target: WritingTarget, in source: String, with replacement: String) throws {
        guard !replacement.isEmpty, file == target.file,
              let editor, let window = editor.window, editor.isEditable,
              (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true,
              !editor.hasMarkedText(), editor.string.utf8.elementsEqual(source.utf8),
              editor.selectedRanges.count == 1, editor.selectedRange() == target.range,
              window.makeFirstResponder(editor), editor.selectedRange() == target.range else {
            throw WritingEditError("源码或选区已变化。请重新选择写入位置。")
        }
        // Use the same NSTextView edit path as typing, so a single ⌘Z undoes the
        // whole replacement and the normal save/build/history policies still apply.
        editor.breakUndoCoalescing()
        editor.insertText(replacement, replacementRange: target.range)
        editor.breakUndoCoalescing()
        editor.scrollRangeToVisible(editor.selectedRange())
    }
}

struct WritingEditError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct SourceCursor: Equatable, Codable {
    let line: Int
    let column: Int

    init(line: Int, column: Int) {
        self.line = line
        self.column = column
    }

    init(in text: NSString, at location: Int) {
        let index = min(max(location, 0), text.length)
        var line = 1
        var start = 0
        while start < index {
            let range = text.lineRange(for: NSRange(location: start, length: 0))
            let end = NSMaxRange(range)
            guard end <= index && range.length > 0,
                  text.rangeOfCharacter(from: .newlines, options: .backwards, range: range).location != NSNotFound else { break }
            start = end
            line += 1
        }
        self.init(line: line, column: index - start + 1)
    }

    func range(in text: NSString) -> NSRange {
        var start = 0
        for _ in 1..<max(line, 1) {
            guard start < text.length else { break }
            start = NSMaxRange(text.lineRange(for: NSRange(location: start, length: 0)))
        }
        var contentsEnd = start
        text.getLineStart(nil, end: nil, contentsEnd: &contentsEnd, for: NSRange(location: start, length: 0))
        let offset = start + min(max(1, column) - 1, contentsEnd - start)
        return NSRange(location: offset, length: 0)
    }
}
