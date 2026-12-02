import AppKit
import SwiftMath
import SwiftUI

struct ExplanationMarkdown: View, Equatable {
    let text: String

    var body: some View {
        let blocks = Self.blocks(in: text)
        VStack(alignment: .leading, spacing: 9) {
            ForEach(blocks.indices, id: \.self) { index in
                blockView(blocks[index])
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            guard url.scheme == "https" else { return .discarded }
            return .systemAction
        })
    }

    private enum Block {
        case paragraph(String), heading(String, Int), item(String, String), quote(String), code(String)
        case equation(String), table([[String]])
    }

    @ViewBuilder private func blockView(_ block: Block) -> some View {
        switch block {
        case .paragraph(let text):
            inline(text).lineSpacing(3)
        case .heading(let text, let level):
            inline(text).font(level <= 2 ? .headline : .subheadline.weight(.semibold))
        case .item(let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: marker).foregroundStyle(.secondary)
                inline(text).lineSpacing(3)
            }
        case .quote(let text):
            HStack(alignment: .top, spacing: 7) {
                Rectangle().fill(Color.accentColor.opacity(0.4)).frame(width: 2)
                inline(text).foregroundStyle(.secondary)
            }
            .padding(.vertical, 3)
            .fixedSize(horizontal: false, vertical: true)
        case .code(let text):
            ScrollView(.horizontal) {
                Text(verbatim: text)
                    .font(.system(.caption, design: .monospaced))
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(8)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        case .equation(let latex):
            if let image = Self.equationImage(latex) {
                ScrollView(.horizontal) {
                    Image(nsImage: image).renderingMode(.template)
                        .foregroundStyle(.primary)
                        .accessibilityLabel(latex)
                        .padding(.vertical, 4)
                }
            } else {
                Text(verbatim: latex).font(.system(.caption, design: .monospaced))
            }
        case .table(let rows):
            ScrollView(.horizontal) {
                Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 6) {
                    ForEach(rows.indices, id: \.self) { row in
                        GridRow {
                            ForEach(rows[row].indices, id: \.self) { column in
                                inline(rows[row][column]).fontWeight(row == 0 ? .semibold : .regular)
                                    .frame(minWidth: 54, idealWidth: 95, maxWidth: 160, alignment: .leading)
                            }
                        }
                        if row < rows.count - 1 { Divider() }
                    }
                }
                .font(.caption)
                .padding(8)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private func inline(_ text: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        if let value = try? AttributedString(markdown: text, options: options) { return Text(value) }
        return Text(verbatim: text)
    }

    private static func equationImage(_ latex: String) -> NSImage? {
        guard !latex.isEmpty, latex.count <= 1_200 else { return nil }
        var renderer = MathImage(latex: latex, fontSize: 17, textColor: .black, labelMode: .display)
        let (error, image, _) = renderer.asImage()
        return error == nil ? image : nil
    }

    private static func blocks(in text: String) -> [Block] {
        let lines = text.components(separatedBy: .newlines)
        var blocks: [Block] = []
        var paragraph: [String] = []
        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))) }
            paragraph.removeAll(keepingCapacity: true)
        }
        let fence = "```"
        var index = 0
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            index += 1
            if line.isEmpty {
                flush()
            } else if line.hasPrefix(fence) {
                flush()
                var code: [String] = []
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    code.append(lines[index])
                    index += 1
                }
                if index < lines.count { index += 1 }
                blocks.append(.code(code.joined(separator: "\n")))
            } else if line == "$$" || line == "\\[" {
                flush()
                let close = line == "$$" ? "$$" : "\\]"
                var math: [String] = []
                while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces) != close {
                    math.append(lines[index])
                    index += 1
                }
                if index < lines.count { index += 1 }
                blocks.append(.equation(math.joined(separator: "\n")))
            } else if line.hasPrefix("$$"), line.hasSuffix("$$"), line.count > 4 {
                flush()
                blocks.append(.equation(String(line.dropFirst(2).dropLast(2))))
            } else if let title = heading(line) {
                flush()
                blocks.append(.heading(title.text, title.level))
            } else if line.hasPrefix(">") {
                flush()
                var quoted = [line.dropFirst().trimmingCharacters(in: .whitespaces)]
                while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    quoted.append(lines[index].trimmingCharacters(in: .whitespaces).dropFirst()
                        .trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                blocks.append(.quote(quoted.joined(separator: "\n")))
            } else if let row = tableRow(line), index < lines.count,
                      let separators = tableRow(lines[index]), separators.count == row.count,
                      separators.allSatisfy({ $0.contains("-") && $0.allSatisfy { "-: ".contains($0) } }) {
                flush()
                var rows = [row]
                index += 1
                while index < lines.count, let next = tableRow(lines[index]), next.count == row.count {
                    rows.append(next)
                    index += 1
                }
                blocks.append(.table(rows))
            } else if let item = PDFSelectionLayout.listItem(in: line) {
                flush()
                blocks.append(.item(["-", "*", "+"].contains(item.marker) ? "•" : item.marker, item.body))
            } else {
                paragraph.append(line)
            }
        }
        flush()
        return blocks
    }

    private static func heading(_ line: String) -> (text: String, level: Int)? {
        let markers = line.prefix(while: { $0 == "#" })
        let level = markers.count
        guard (1...6).contains(level), line.dropFirst(level).first == " " else { return nil }
        return (line.dropFirst(level + 1).trimmingCharacters(in: .whitespaces), level)
    }

    private static func tableRow(_ line: String) -> [String]? {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard text.contains("|") else { return nil }
        let content = text.trimmingCharacters(in: CharacterSet(charactersIn: "|"))
        let cells = content.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        return (2...8).contains(cells.count) ? cells : nil
    }
}
