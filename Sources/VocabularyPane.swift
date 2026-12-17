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
            .background(.thinMaterial)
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
        .task(id: discovery.documentID) {
            await discovery.prepareIndex()
        }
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
            Text("将删除本文的识别结果和正文进度。下次识别会从头开始，并重新消耗 API 额度。单词本和复习进度会保留。")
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
            if !discovery.historyUnavailable {
                coverage
            }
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
            Text("每次点击识别只调用一次翻译 API。识别正文会附带相关历史词条，单查选区不计入正文进度。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func pageLabel(_ pages: [Int]) -> String {
        var parts: [String] = []
        var remaining = pages[...]
        while let first = remaining.popFirst() {
            var last = first
            while let next = remaining.first, next - 1 == last {
                last = next
                remaining = remaining.dropFirst()
            }
            parts.append(last == first ? "\(first)" : "\(first)–\(last)")
        }
        return "第 " + parts.joined(separator: "、") + " 页"
    }

    @ViewBuilder private var coverage: some View {
        if let progress = discovery.progress {
            if progress.total == 0 {
                Label("没有提取到可识别的英文正文。可选中文字单独识别，扫描件请先做 OCR。", systemImage: "doc.text.magnifyingglass")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("正文识别进度").fontWeight(.medium)
                        Spacer()
                        Text("\(progress.completed) / \(progress.total) 段 · \(progress.completed * 100 / progress.total)%")
                            .monospacedDigit()
                    }
                    .font(.callout)
                    ProgressView(value: Double(progress.completed), total: Double(progress.total))
                        .tint(progress.isComplete ? .green : Color.accentColor)
                        .accessibilityLabel("正文识别进度")
                    if progress.isComplete {
                        Label("可识别的正文已全部处理，不会重复发送。", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else if let next = progress.next {
                        Picker("每批上限", selection: Binding(
                            get: { discovery.batchLimit }, set: { discovery.setBatchLimit($0) }
                        )) {
                            ForEach(VocabularyDiscovery.batchLimits, id: \.self) { limit in
                                Text("\(limit) 字符").tag(limit)
                            }
                        }
                        .pickerStyle(.menu).controlSize(.small).fixedSize()
                        .disabled(discovery.busy || discovery.needsSave)
                        .help("只调整本篇论文的正文批次。接口较慢时可选小一些。调整上限不会调用 API，也不影响选区。")
                        let prefix = discovery.busy ? "本批正文" : (next.retry ? "待重试" : "下一批")
                        Text("\(prefix) · \(pageLabel(next.pages.keys.sorted())) · \(next.characterCount) 字符")
                            .foregroundStyle(.secondary)
                        if next.retry {
                            Text("上次回复被截断，这部分仍未完成。点击重试会再次消耗 API 额度。")
                                .foregroundStyle(.orange)
                        }
                    }
                    if progress.skippedPages > 0 {
                        Text("有 \(progress.skippedPages) 页未提取到英文正文，未计入进度。")
                            .foregroundStyle(.secondary)
                    }
                    if progress.restoredLegacy {
                        Text("进度包含按旧版取样规则还原的正文。").foregroundStyle(.secondary)
                    } else if discovery.hasLegacyRounds, case .project = discovery.scope {
                        Text("旧版未记录初稿内容，进度从新版开始计算。").foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .help("按 PDF 可提取的英文正文分段统计。完整收到回复才算完成，重复句子只处理一次。进度不代表模型找到了所有值得学的词。")
            }
        } else if discovery.pageCount > 0 {
            Text("正在本机整理正文 · \(discovery.scannedPages) / \(discovery.pageCount) 页")
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            ProgressView(value: Double(discovery.scannedPages), total: Double(discovery.pageCount))
        }
    }

    @ViewBuilder private var actions: some View {
        if let next = discovery.progress?.next {
            let title = next.retry ? "重试未完成的正文" : (discovery.rounds.contains { !$0.selection } ? "继续发现新词" : "识别本文词汇")
            Button(title) { discovery.identify(selectionOnly: false) }
                .buttonStyle(.borderedProminent)
                .help("只处理这一批正文，已完成的句子会跳过")
        }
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
        let page = round.sourcePages.flatMap { $0.isEmpty ? nil : " · " + pageLabel($0) } ?? ""
        let source = (round.selection ? "选区" : "正文") + page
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
