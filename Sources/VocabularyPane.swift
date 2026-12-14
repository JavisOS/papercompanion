import SwiftUI

struct VocabularyBookButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("单词本", systemImage: "book.closed") { openWindow(id: "vocabulary") }
            .help("打开单词本，查看词条或练习（⇧⌘L）")
    }
}

struct VocabularyPane: View {
    @ObservedObject var discovery: VocabularyDiscovery
    @ObservedObject var book: VocabularyBook
    let configuration: APIConfiguration
    let source: String?
    let openSettings: () -> Void

    @ViewState private var newOnly = true
    @ViewState private var lastAddition: VocabularyEntry?

    private var configured: Bool {
        (try? configuration.checkedModel()) != nil && (try? configuration.endpoint()) != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VocabularyBookButton()
                    .labelStyle(.titleAndIcon)
                Spacer()
                Button(action: openSettings) {
                    Label(configured ? configuration.model : "配置 API", systemImage: "gearshape")
                        .lineLimit(1).truncationMode(.middle)
                }
                .help("识别词汇使用翻译 API，点这里修改设置")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 13).padding(.vertical, 10)
            .background(Color(nsColor: .controlBackgroundColor))
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let source {
                        if discovery.terms.isEmpty { introduction }
                        controls
                        if let message = discovery.errorMessage { error(message) }
                        if let message = book.errorMessage { error(message) }
                        if !discovery.terms.isEmpty { suggestions(source: source) }
                    } else {
                        Label("打开 PDF 或编译出预览后，就可以在这里识别词汇。", systemImage: "doc.text")
                            .foregroundStyle(.secondary).padding(.top, 12)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(13)
            }
            .id(discovery.resultID)
        }
        .onChange(of: discovery.resultID, initial: true) { _, _ in
            // Show the definition even if the user explicitly looks up a word they already know.
            newOnly = !(discovery.singleLookup && discovery.terms.first.flatMap { book.entry(for: $0.term) } != nil)
            lastAddition = nil
        }
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "text.book.closed")
                .font(.system(size: 27, weight: .light)).foregroundStyle(.tint)
            Text("从论文里学英语").font(.title3.weight(.semibold))
            Text("找出值得积累的单词和写作搭配，结合原句理解用法。也可以在 PDF 里选中一个词或一段话，单独识别。")
                .foregroundStyle(.secondary).lineSpacing(3)
        }
        .padding(.top, 8)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if discovery.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("正在识别词汇…")
                    Spacer()
                    Button("取消", action: discovery.cancel)
                }
            } else if !configured {
                Button("配置翻译 API…", action: openSettings)
                    .buttonStyle(.borderedProminent)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { actions }.fixedSize()
                    VStack(alignment: .leading, spacing: 6) { actions }
                }
            }
            Text("点击后调用一次翻译 API。识别本文会发送正文摘录，识别选区只发送选中文字，最多 12,000 个字符。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var actions: some View {
        Button("识别本文词汇") { discovery.identify(selectionOnly: false) }
            .buttonStyle(.borderedProminent)
            .help("从 PDF 的不同页面抽取英文正文，每次最多推荐 16 条")
        Button("只识别选区") { discovery.identify(selectionOnly: true) }
            .disabled(!discovery.hasSelection)
            .help("先在 PDF 中选中英文，只将选区发给翻译 API")
    }

    private func suggestions(source: String) -> some View {
        let fresh = discovery.terms.filter { book.entry(for: $0.term) == nil }
        let visible = newOnly ? fresh : discovery.terms
        return VStack(alignment: .leading, spacing: 11) {
            Divider()
            HStack {
                Text("新词 \(fresh.count) / \(discovery.terms.count)").font(.headline)
                Spacer(minLength: 3)
                Toggle("仅看新词", isOn: $newOnly)
                    .toggleStyle(.checkbox).controlSize(.small)
            }
            if let lastAddition, book.entry(for: lastAddition.word.term) == lastAddition {
                HStack {
                    Text(lastAddition.mastered ? "已掌握 · \(lastAddition.word.term)" : "已加入 · \(lastAddition.word.term)")
                        .foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button("撤销") {
                        book.remove(id: lastAddition.id)
                        if book.errorMessage == nil { self.lastAddition = nil }
                    }
                    .buttonStyle(.link)
                }
                .font(.callout)
            }
            if visible.isEmpty {
                Text("这些词都已加入或标为已掌握。取消「仅看新词」可以查看全部。")
                    .foregroundStyle(.secondary)
            }
            ForEach(visible, id: \.term) { word in
                card(word, source: source, entry: book.entry(for: word.term))
            }
        }
    }

    private func card(_ word: VocabularyTerm, source: String, entry: VocabularyEntry?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(verbatim: word.term).font(.system(size: 16, weight: .semibold)).textSelection(.enabled)
                Spacer(minLength: 0)
                Button("第 \(word.page) 页") { discovery.reveal(word) }
                    .buttonStyle(.link).font(.caption).fixedSize()
                    .help("回到 PDF 查看原文")
            }
            Text(verbatim: word.meaning).textSelection(.enabled)
            if VocabularyBook.key(word.example) != VocabularyBook.key(word.term) {
                Text(VocabularyExample.highlighted(word))
                    .font(.callout).foregroundStyle(.secondary).lineSpacing(2)
                    .textSelection(.enabled)
            }
            HStack(spacing: 6) {
                if let entry {
                    Text(entry.mastered ? "已掌握" : "已在单词本").foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button(entry.mastered ? "重新学习" : "标为已掌握") {
                        book.setMastered(!entry.mastered, id: entry.id)
                    }
                } else {
                    Button("加入单词本") { add(word, source: source, mastered: false) }
                    Spacer(minLength: 0)
                    Toggle("已掌握", isOn: Binding(
                        get: { false },
                        set: { if $0 { add(word, source: source, mastered: true) } }
                    ))
                    .toggleStyle(.checkbox)
                    .help("以后在其他论文里遇到这个表达，也会自动从新词中隐藏")
                }
            }
            .controlSize(.small)
            .padding(.top, 2)
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
    }

    private func add(_ word: VocabularyTerm, source: String, mastered: Bool) {
        guard book.entry(for: word.term) == nil else { return }
        book.add(word, source: source, mastered: mastered)
        lastAddition = book.entry(for: word.term)
    }

    private func error(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle")
            .font(.callout).foregroundStyle(.orange).textSelection(.enabled)
    }
}
