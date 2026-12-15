import SwiftUI

struct PaperHelpView: View {
    @ViewState private var query = ""
    @ViewState private var selection: PaperHelpTopic? = .start

    private var matches: [PaperHelpTopic] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return PaperHelpTopic.allCases.filter { topic in
            terms.allSatisfy { topic.searchText.localizedStandardContains(String($0)) }
        }
    }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 8) {
                TextField("搜索帮助", text: $query)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .paperGlass(cornerRadius: 15)
                    .padding([.horizontal, .top], 10)
                List(selection: $selection) {
                    ForEach(matches) { topic in
                        Label(topic.title, systemImage: topic.icon).tag(topic)
                    }
                }
                .listStyle(.sidebar)
            }
            .navigationSplitViewColumnWidth(min: 155, ideal: 185, max: 240)
        } detail: {
            if let topic = selection.flatMap({ matches.contains($0) ? $0 : nil }) ?? matches.first {
                article(topic).id(topic)
            } else {
                ContentUnavailableView("没有找到相关文章", systemImage: "magnifyingglass",
                                       description: Text("试试「缩放」「密钥」或「编译」。"))
            }
        }
        .onChange(of: query) { _, _ in
            if let selection, matches.contains(selection) { return }
            selection = matches.first
        }
        .frame(minWidth: 630, minHeight: 420)
        .paperCanvas()
    }

    private func article(_ topic: PaperHelpTopic) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 19) {
                Label(topic.title, systemImage: topic.icon)
                    .font(.system(size: 25, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                ExplanationMarkdown(text: topic.body)
                    .font(.system(size: 14))
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.vertical, 25)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }
}

private enum PaperHelpTopic: String, CaseIterable, Identifiable {
    case start, reading, api, explain, vocabulary, writing, troubleshooting

    var id: Self { self }

    var title: String {
        switch self {
        case .start: "快速上手"
        case .reading: "阅读 PDF"
        case .api: "翻译和 API 设置"
        case .explain: "用 AI 解释论文"
        case .vocabulary: "学词汇与复习"
        case .writing: "编辑 LaTeX"
        case .troubleshooting: "常见问题"
        }
    }

    var icon: String {
        switch self {
        case .start: "book"
        case .reading: "doc.text"
        case .api: "character.bubble"
        case .explain: "bubble.left.and.text.bubble.right"
        case .vocabulary: "book.closed"
        case .writing: "chevron.left.forwardslash.chevron.right"
        case .troubleshooting: "questionmark.circle"
        }
    }

    var searchText: String { title + "\n" + body }

    var body: String {
        Self.articles[self] ?? "帮助内容暂时无法读取。"
    }

    private static let articles: [Self: String] = Dictionary(uniqueKeysWithValues: allCases.compactMap { topic in
        guard let url = Bundle.main.url(forResource: topic.rawValue, withExtension: "md", subdirectory: "Help"),
              let text = try? String(contentsOf: url, encoding: .utf8),
              let titleEnd = text.firstIndex(of: "\n") else { return nil }
        return (topic, String(text[titleEnd...]).trimmingCharacters(in: .whitespacesAndNewlines))
    })
}
