import SwiftUI

struct VocabularyBookView: View {
    @ObservedObject var book: VocabularyBook
    @ViewState private var query = ""
    @ViewState private var filter = Filter.all
    @ViewState private var selection: String?
    @ViewState private var removal: VocabularyEntry?
    @ViewState private var writeEnglish = false
    @ViewState private var dueOnly = true
    @ViewState private var practice: [String] = []

    private enum Filter: String, CaseIterable {
        case all = "全部词条", learning = "学习中", due = "待复习", mastered = "已掌握"
    }

    var body: some View {
        VStack(spacing: 0) {
            if !practice.isEmpty {
                VocabularyPractice(book: book, ids: practice, writeEnglish: writeEnglish) {
                    practice = []
                }
            } else if book.entries.isEmpty && book.errorMessage != nil {
                ContentUnavailableView("无法显示单词本", systemImage: "exclamationmark.triangle")
            } else if book.entries.isEmpty {
                ContentUnavailableView("单词本还是空的", systemImage: "book.closed",
                                       description: Text("在阅读或写作区打开「词汇」，点击「识别本文词汇」，\n再把想学的词或短语加入单词本。"))
            } else {
                TimelineView(.everyMinute) { _ in
                    browser(now: Date())
                }
            }
            if let error = book.errorMessage {
                Divider()
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
        }
        .frame(minWidth: 680, minHeight: 500)
        .paperCanvas()
        .alert("移除这个词条？", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { entry in
            Button("移除", role: .destructive) { book.remove(id: entry.id) }
            Button("取消", role: .cancel) {}
        } message: { entry in
            Text("「\(entry.word.term)」的学习记录也会删除。以后识别论文时，可能再次推荐这个词条。")
        }
    }

    private func browser(now: Date) -> some View {
        let learning = book.entries.filter { !$0.mastered }
        let due = learning.filter { $0.nextReview <= now }
        let visible = filteredEntries(learning: learning, due: due)
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("学习中 \(learning.count) · 已掌握 \(book.entries.count - learning.count)")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Picker("练习方向", selection: $writeEnglish) {
                    Text("看英写中").tag(false)
                    Text("看中写英").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Picker("练习范围", selection: $dueOnly) {
                    Text("待复习 \(due.count)").tag(true)
                    Text("全部学习中 \(learning.count)").tag(false)
                }
                .labelsHidden().fixedSize()
                Button("开始练习") {
                    practice = book.reviewQueue(dueOnly: dueOnly).map(\.id).shuffled()
                }
                .paperAction(primary: true)
                .disabled(dueOnly ? due.isEmpty : learning.isEmpty)
                .help("只练习尚未掌握的词条。选择「全部学习中」可提前复习。")
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .paperGlass(cornerRadius: 19)
            .padding(10)
            HSplitView {
                sidebar(visible, now: now).frame(minWidth: 200, idealWidth: 245, maxWidth: 330)
                Group {
                    if let entry = visible.first(where: { $0.id == selection }) ?? visible.first {
                        details(entry, now: now).id(entry.id)
                    } else {
                        ContentUnavailableView("没有符合条件的词条", systemImage: "magnifyingglass",
                                               description: Text("换个关键词，或切换到「全部词条」。"))
                    }
                }
                .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: visible.map(\.id), initial: true) { _, ids in
            if selection.map(ids.contains) != true { selection = ids.first }
        }
    }

    private func filteredEntries(learning: [VocabularyEntry], due: [VocabularyEntry]) -> [VocabularyEntry] {
        let entries = switch filter {
        case .all: book.entries
        case .learning: learning
        case .due: due
        case .mastered: book.entries.filter(\.mastered)
        }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return entries }
        return entries.filter { entry in
            [entry.word.term, entry.word.meaning, entry.source].contains { $0.localizedStandardContains(text) }
        }
    }

    private func sidebar(_ entries: [VocabularyEntry], now: Date) -> some View {
        VStack(spacing: 8) {
            TextField("搜索英文、中文或论文", text: $query)
                .textFieldStyle(.roundedBorder).padding([.top, .horizontal], 12)
            HStack {
                Picker("筛选词条", selection: $filter) {
                    ForEach(Filter.allCases, id: \.self) { Text($0.rawValue) }
                }
                .labelsHidden().fixedSize()
                Spacer()
                Text("\(entries.count) 条").font(.callout).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            List(entries, selection: $selection) { entry in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(entry.word.term).font(.headline).lineLimit(1)
                        Spacer()
                        if entry.mastered {
                            Image(systemName: "checkmark.circle").accessibilityLabel("已掌握")
                        } else if entry.nextReview <= now {
                            Image(systemName: "clock").accessibilityLabel("待复习")
                        }
                    }
                    Text(entry.word.meaning).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(.vertical, 4).tag(entry.id)
                .accessibilityElement(children: .combine)
            }
            .listStyle(.inset).accessibilityLabel("单词和短语")
        }
    }

    private func details(_ entry: VocabularyEntry, now: Date) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(entry.word.displayTerm).font(.system(size: 29, weight: .semibold, design: .serif))
                        Text(entry.word.meaning).font(.title3)
                        if let use = entry.word.use {
                            Label(use, systemImage: "lightbulb").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    VocabularyExample(entry: entry)
                    Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        Text("学习记录").font(.headline)
                        LabeledContent("练习 \(entry.attempts) 次", value: "记住 \(entry.correct) 次")
                        if let date = entry.lastReview {
                            LabeledContent("上次练习") { Text(date, format: .dateTime.month().day().hour().minute()) }
                        }
                        LabeledContent("下次复习") {
                            if entry.mastered {
                                Text("已掌握，不再安排")
                            } else if entry.nextReview <= now {
                                Text("现在").foregroundStyle(Color.accentColor)
                            } else {
                                Text(entry.nextReview, format: .dateTime.month().day().hour().minute())
                            }
                        }
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(24)
            }
            Divider()
            HStack {
                Button("移除…", systemImage: "trash", role: .destructive) { removal = entry }
                Spacer()
                Button(entry.mastered ? "重新学习" : "标为已掌握",
                       systemImage: entry.mastered ? "arrow.counterclockwise" : "checkmark.circle") {
                    book.setMastered(!entry.mastered, id: entry.id)
                }
            }
            .padding(15)
        }
    }
}

struct VocabularyExample: View {
    let entry: VocabularyEntry

    static func highlighted(_ word: VocabularyTerm) -> AttributedString {
        var text = AttributedString(word.example)
        if let range = text.range(of: word.term, options: .caseInsensitive) {
            text[range].inlinePresentationIntent = .stronglyEmphasized
            text[range].foregroundColor = .accentColor
        }
        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !entry.word.example.isEmpty, VocabularyBook.key(entry.word.example) != entry.id {
                Text(Self.highlighted(entry.word)).font(.system(size: 15)).lineSpacing(4)
            }
            HStack(alignment: .firstTextBaseline) {
                Label(entry.source, systemImage: "doc.text")
                Spacer(minLength: 0)
                Text("第 \(entry.word.page) 页").fixedSize()
            }
            .font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14).background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct VocabularyPractice: View {
    @ObservedObject var book: VocabularyBook
    let ids: [String]
    let writeEnglish: Bool
    let close: () -> Void
    @ViewState private var index = 0
    @ViewState private var graded = 0
    @ViewState private var remembered = 0

    var body: some View {
        if index == ids.count {
            VStack(spacing: 16) {
                Image(systemName: "checkmark.circle").font(.system(size: 40)).foregroundStyle(Color.accentColor)
                Text("本轮完成").font(.title)
                Text("练习 \(graded) 个词条，记住 \(remembered) 个").foregroundStyle(.secondary)
                if graded > remembered { Text("没记住的词条将在 10 分钟后重新加入待复习列表。") }
                Button("返回单词本", action: close).buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(spacing: 16) {
                Text(writeEnglish ? "看中写英" : "看英写中").font(.headline)
                ProgressView(value: Double(index + 1), total: Double(ids.count)).accessibilityLabel("练习进度")
                Text("\(index + 1) / \(ids.count)").monospacedDigit()
                Button("结束练习", action: close).help("已完成的练习会保留")
            }
            .padding(16)
            Divider()
            let current = ids[index]
            if let entry = book.entries.first(where: { $0.id == current }), !entry.mastered {
                VocabularyCard(entry: entry, writeEnglish: writeEnglish) { accepted in
                    // Each card submits at most once, even when two clicks arrive together.
                    guard ids.indices.contains(index), ids[index] == current else { return }
                    book.grade(id: current, remembered: accepted)
                    guard book.errorMessage == nil else { return }
                    graded += 1
                    if accepted { remembered += 1 }
                    index += 1
                }
                .id(current)
            } else {
                VStack(spacing: 12) {
                    Text("这条词汇已移出学习列表。")
                    Button("跳过") {
                        if ids.indices.contains(index), ids[index] == current { index += 1 }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

private struct VocabularyCard: View {
    let entry: VocabularyEntry
    let writeEnglish: Bool
    let grade: (Bool) -> Void
    @ViewState private var attempt = ""
    @ViewState private var hintVisible = false
    @ViewState private var revealed = false
    @FocusState private var typing: Bool

    private var answer: String { writeEnglish ? entry.word.term : entry.word.meaning }
    private var prompt: String {
        guard writeEnglish else { return entry.word.term }
        return entry.word.meaning.replacingOccurrences(of: entry.word.term, with: "____", options: .caseInsensitive)
    }
    private var blank: Bool { attempt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 22) {
                    Text(prompt)
                        .font(.system(size: 28, weight: .semibold, design: .serif))
                        .multilineTextAlignment(.center).textSelection(.enabled)
                    if revealed { comparison } else { question }
                }
                .padding(.vertical, revealed ? 24 : 62)
                .frame(maxWidth: 510).padding(.horizontal, 24)
                .frame(maxWidth: .infinity)
            }
            if revealed {
                Divider()
                HStack(spacing: 14) {
                    Text("按自己的理解评分").foregroundStyle(.secondary)
                    Button("还没记住") { grade(false) }
                    Button("记住了") { grade(true) }.buttonStyle(.borderedProminent)
                }
                .padding(16)
            }
        }
    }

    private var question: some View {
        VStack(spacing: 14) {
            TextField(writeEnglish ? "写出英文单词或短语" : "写出中文意思", text: $attempt)
                .textFieldStyle(.roundedBorder).controlSize(.large)
                .focused($typing)
                .onSubmit { if !blank { revealed = true } }
                .task(id: entry.id) {
                    // Let the previous card (or the list's search field) relinquish focus first.
                    await Task.yield()
                    if !Task.isCancelled { typing = true }
                }
            HStack {
                if hintVisible {
                    Text(hint).font(.system(.body, design: .monospaced)).foregroundStyle(.secondary)
                } else {
                    Button("提示", systemImage: "lightbulb") {
                        hintVisible = true
                        typing = true
                    }
                }
                Spacer()
                Button(blank ? "查看答案" : "核对答案") { revealed = true }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var hint: String {
        answer.split(whereSeparator: \.isWhitespace).map {
            $0.count > 1 ? $0.prefix(1) + String(repeating: "·", count: $0.count - 1) : "·"
        }.joined(separator: " ")
    }

    private var comparison: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !blank {
                LabeledContent("你的答案", value: attempt)
            }
            LabeledContent("参考答案", value: answer).font(.headline)
            if !blank {
                if VocabularyBook.matches(attempt, answer: answer) {
                    Label("与参考答案一致", systemImage: "checkmark.circle").foregroundStyle(.green)
                } else {
                    Text("写法不同。如果意思相同，也可以选「记住了」。").foregroundStyle(.secondary)
                }
            }
            VocabularyExample(entry: entry)
        }
        .textSelection(.enabled)
    }
}
