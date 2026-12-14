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
    @ViewState private var section = Section.latest
    @ViewState private var clearing: UUID?

    private enum Section: Hashable {
        case latest, all, past(UUID)
    }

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
                        if discovery.rounds.isEmpty { introduction }
                        controls
                        if let message = discovery.errorMessage { error(message) }
                        if let message = book.errorMessage { error(message) }
                        if let latest = discovery.rounds.last {
                            suggestions(source: source, latest: latest)
                        }
                    } else {
                        Label("打开 PDF 或编译出预览后，就可以在这里识别词汇。", systemImage: "doc.text")
                            .foregroundStyle(.secondary).padding(.top, 12)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(13)
            }
            .id(section)
        }
        .id(discovery.resultID)
        .onChange(of: discovery.resultID, initial: true) { _, _ in
            section = .latest
            newOnly = discovery.rounds.last?.selection != true
            lastAddition = nil
            clearing = nil
        }
        .alert("清除本文的词汇识别记录？", isPresented: Binding(
            get: { clearing != nil }, set: { if !$0 { clearing = nil } }
        ), presenting: clearing) { id in
            Button("清除记录", role: .destructive) {
                if discovery.resultID == id { discovery.clearHistory() }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("将删除本文各轮识别结果，下一次从头识别。单词本和复习进度会保留。")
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
            } else if discovery.historyUnavailable {
                Button("重新读取记录", action: discovery.reloadHistory)
            } else if discovery.needsSave {
                Button("重试保存", action: discovery.saveHistory)
            } else if !configured {
                Button("配置翻译 API…", action: openSettings)
                    .buttonStyle(.borderedProminent)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { actions }.fixedSize()
                    VStack(alignment: .leading, spacing: 6) { actions }
                }
            }
            Text("每次点击调用一次翻译 API。发送最多 12,000 字符的正文摘录及相关已识别英文词，或仅发送选区。每轮结果保存在本机。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var actions: some View {
        Button(discovery.rounds.isEmpty ? "识别本文词汇" : "继续发现新词") { discovery.identify(selectionOnly: false) }
            .buttonStyle(.borderedProminent)
            .help("轮换 PDF 正文摘录，并排除本文已经识别过的英文词汇")
        Button("只识别选区") { discovery.identify(selectionOnly: true) }
            .disabled(!discovery.hasSelection)
            .help("先在 PDF 中选中英文，只将选区发给翻译 API")
    }

    private func suggestions(source: String, latest: VocabularyRound) -> some View {
        let current: VocabularyRound? = switch section {
        case .all: nil
        case .latest: latest
        case .past(let id): discovery.rounds.first { $0.id == id }
        }
        let words = current?.words ?? discovery.terms
        let filterRepeats = section == .latest && !latest.selection
        let pool = filterRepeats ? discovery.latestNovel : words
        let known = Dictionary(uniqueKeysWithValues: book.entries.map { ($0.id, $0) })
        let fresh = pool.filter { known[VocabularyBook.key($0.term)] == nil }
        let visible = newOnly ? fresh : words
        return VStack(alignment: .leading, spacing: 11) {
            Divider()
            historyMenu
            if let current {
                usageDetails(current)
            } else {
                DisclosureGroup("查看各轮用量") {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(discovery.rounds.enumerated().reversed()), id: \.element.id) { index, round in
                            usageDetails(round, prefix: "第 \(index + 1) 轮 · ")
                        }
                    }
                    .padding(.top, 5)
                }
                .font(.callout)
            }
            if current?.truncated == true {
                error("模型输出达到上限，仅保留已完整返回并通过核对的词条。")
            }
            HStack {
                Text("新词 \(fresh.count) / \(words.count)").font(.headline)
                Spacer(minLength: 3)
                Toggle("仅看新词", isOn: $newOnly)
                    .toggleStyle(.checkbox).controlSize(.small)
            }
            if filterRepeats && words.count > pool.count {
                Text("本轮有 \(words.count - pool.count) 条在本文出现过。取消「仅看新词」可查看。")
                    .font(.caption).foregroundStyle(.secondary)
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
                if pool.isEmpty {
                    Text("本轮没有发现新词。可以回看本文全部词汇，或选一段感兴趣的英文单独识别。")
                        .foregroundStyle(.secondary)
                } else {
                    Text("这些词都已加入或标为已掌握。取消「仅看新词」可以查看全部。")
                        .foregroundStyle(.secondary)
                }
            }
            LazyVStack(spacing: 11) {
                ForEach(visible, id: \.term) { word in
                    card(word, source: source, entry: known[VocabularyBook.key(word.term)])
                }
            }
        }
    }

    private func usageDetails(_ round: VocabularyRound, prefix: String = "") -> some View {
        let source = round.selection ? "选区" : "正文"
        return VStack(alignment: .leading, spacing: 3) {
            if let count = round.excludedTermCount {
                let history = count == 0 ? "未附带历史词条" : "附带 \(count.formatted()) 个历史词条"
                Text(verbatim: prefix + source + " · " + history)
                Text(verbatim: ExplanationTokenUsage.summary(round.usage))
                    .monospacedDigit()
            } else {
                Text(verbatim: prefix + source + " · 旧版未记录用量")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .help("用量来自本轮翻译 API 的回复。输入包含指令、原文和附带的英文词条。历史词条列表最多 4,000 个字符。")
    }

    private var historyMenu: some View {
        HStack(spacing: 8) {
            Picker("识别记录", selection: Binding(
                get: { section }, set: { choice in
                    section = choice
                    newOnly = choice == .latest && discovery.rounds.last?.selection != true
                    lastAddition = nil
                }
            )) {
                Text("最近一轮 · 第 \(discovery.rounds.count) 轮").tag(Section.latest)
                Text("本文全部 · \(discovery.terms.count) 词").tag(Section.all)
                if discovery.rounds.count > 1 {
                    Divider()
                    ForEach(Array(discovery.rounds.dropLast().enumerated().reversed()), id: \.element.id) { index, item in
                        let when = item.date.formatted(.dateTime.month().day().hour().minute())
                        Text("第 \(index + 1) 轮 · \(item.selection ? "选区" : "本文") · \(item.words.count) 词 · \(when)")
                            .tag(Section.past(item.id))
                    }
                }
            }
            .labelsHidden().lineLimit(1)
            .help("查看各轮识别记录或本文全部词汇，不调用 API")
            Button("清除本文识别记录", systemImage: "trash") { clearing = discovery.resultID }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
                .disabled(discovery.busy)
                .help("清除本文的识别记录，保留单词本")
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
