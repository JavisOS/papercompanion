import Combine
import PDFKit

/// Opening a document restores suggestions locally. Only an explicit button press starts a request.
@MainActor
final class VocabularyDiscovery: ObservableObject {
    @Published private(set) var terms: [VocabularyTerm] = []
    @Published private(set) var busy = false
    @Published private(set) var hasSelection = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var resultID: UUID?
    @Published private(set) var rounds: [VocabularyRound] = []
    @Published private(set) var latestNovel: [VocabularyTerm] = []
    @Published private(set) var needsSave = false
    @Published private(set) var historyUnavailable = false
    private(set) var scope: VocabularyScope?
    private let directory: URL?
    private var history: VocabularyHistory?
    private var pending: [VocabularyScope: (VocabularyHistory, [VocabularyRound])] = [:]
    var wholeRounds: Int { rounds.lazy.filter { !$0.selection }.count }

    private weak var document: PDFDocument?
    private weak var view: PDFView?
    private var request: Task<Void, Never>?
    private let api: PaperAPI
    private let credential: @MainActor () throws -> (APIConfiguration, String)

    init(api: PaperAPI, directory: URL? = nil,
         credential: @escaping @MainActor () throws -> (APIConfiguration, String)) {
        self.api = api
        self.directory = directory
        self.credential = credential
    }

    deinit { request?.cancel() }

    func open(_ newDocument: PDFDocument?, scope: VocabularyScope? = nil) {
        guard document !== newDocument || newDocument == nil || self.scope != scope else { return }
        cancel()
        document = newDocument
        hasSelection = false
        if needsSave, let previous = self.scope, let history {
            pending[previous] = (history, rounds)
        }
        self.scope = newDocument == nil ? nil : scope
        if let current = self.scope, let (storage, items) = pending.removeValue(forKey: current) {
            history = storage
            display(items)
            needsSave = true
            historyUnavailable = false
            errorMessage = "本轮记录还未写入磁盘。请在退出纸间前重试保存。"
            return
        }
        needsSave = false
        history = self.scope.flatMap { scope in directory.map { VocabularyHistory(directory: $0, scope: scope) } }
        reloadHistory()
    }

    func reloadHistory() {
        guard !busy, !needsSave else { return }
        do {
            display(try history?.load() ?? [])
            historyUnavailable = false
            errorMessage = nil
        } catch {
            display([])
            historyUnavailable = true
            errorMessage = "无法读取本文的词汇识别记录，已暂停识别以保护原记录。请检查 VocabularyHistory 文件夹。"
        }
    }

    private func display(_ items: [VocabularyRound]) {
        var seen = Set<String>()
        let earlier = items.dropLast().reversed().flatMap(\.words).filter {
            seen.insert(VocabularyBook.key($0.term)).inserted
        }
        let latest = items.last?.words ?? []
        latestNovel = latest.filter { !seen.contains(VocabularyBook.key($0.term)) }
        let updated = Set(latest.map { VocabularyBook.key($0.term) })
        terms = latest + earlier.filter { !updated.contains(VocabularyBook.key($0.term)) }
        rounds = items
        resultID = items.last?.id
    }

    func saveHistory() {
        guard !historyUnavailable else { return }
        do {
            try history?.save(rounds)
            needsSave = false
            errorMessage = nil
        } catch {
            needsSave = true
            errorMessage = "本轮识别还未保存，请检查磁盘或原文件后重试。重试保存不会调用 API。"
        }
    }

    func clearHistory() {
        guard !busy, !historyUnavailable else { return }
        do {
            try history?.save([])
            needsSave = false
            errorMessage = nil
            display([])
        } catch {
            errorMessage = "无法清除本文记录。请检查文件是否被修改或没有写入权限。"
        }
    }

    func attach(_ view: PDFView) {
        self.view = view
        selectionChanged(in: view)
    }

    func selectionChanged(in view: PDFView) {
        guard view === self.view, view.document === document else { return }
        let selected = view.currentSelection?.pages.isEmpty == false
        if hasSelection != selected { hasSelection = selected }
    }

    func cancel() {
        request?.cancel()
        request = nil
        busy = false
    }

    func identify(selectionOnly: Bool) {
        guard !busy, !historyUnavailable, !needsSave, let document else { return }
        errorMessage = nil
        let config: APIConfiguration
        let key: String
        let selected: [Int: String]?
        do {
            try history?.checkUnchanged()
            selected = selectionOnly ? try selectedPages(in: document) : nil
            (config, key) = try credential()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        let round = wholeRounds
        let exclusions = selectionOnly ? [] : terms.map(\.term)
        busy = true
        request = Task { [weak self, api] in
            do {
                try Task.checkCancellation()
                let pages: [Int: String]
                if let selected { pages = selected }
                else { pages = try await VocabularyExtraction.sample(document, round: round) }
                try Task.checkCancellation()
                let result = try await VocabularyExtraction.discover(
                    pages: pages, configuration: config, key: key, api: api, selection: selectionOnly, excluding: exclusions
                )
                try Task.checkCancellation()
                guard let self, self.document === document else { return }
                // Empty and repeat-only responses also advance the sampling cursor.
                let item = VocabularyRound(id: UUID(), date: Date(), selection: selectionOnly,
                                           truncated: result.truncated, words: result.words,
                                           usage: result.usage, excludedTermCount: result.excludedTermCount)
                display(rounds + [item])
                saveHistory()
            } catch {
                guard !Task.isCancelled, self?.document === document else { return }
                if let usage = (error as? ExplanationAPIFailure)?.usage {
                    self?.errorMessage = error.localizedDescription + "\n本次请求 · " + ExplanationTokenUsage.summary(usage)
                } else {
                    self?.errorMessage = error.localizedDescription
                }
            }
            self?.busy = false
            self?.request = nil
        }
    }

    private func selectedPages(in document: PDFDocument) throws -> [Int: String] {
        let missing = ReaderError.message("请先在 PDF 中选中英文单词、短语或段落。")
        guard let view, view.document === document, let selection = view.currentSelection else { throw missing }
        guard (selection.string?.count ?? 0) <= VocabularyExtraction.characterLimit else {
            throw ReaderError.message("选区过长，请缩短到 12,000 个字符以内。")
        }
        var pages: [Int: String] = [:]
        for page in selection.pages {
            let index = document.index(for: page)
            guard (0..<document.pageCount).contains(index) else { throw missing }
            let piece = PDFSelection(document: document)
            for offset in 0..<selection.numberOfTextRanges(on: page) {
                let range = selection.range(at: offset, on: page)
                guard range.location != NSNotFound, range.length > 0,
                      let part = page.selection(for: range) else { continue }
                piece.add(part)
            }
            let text = PDFSelectionLayout(selection: piece).blocks.compactMap { block -> String? in
                if case .prose(let text) = block { return text }
                return nil
            }.joined(separator: "\n")
            if !text.isEmpty { pages[index + 1] = text }
        }
        guard !pages.isEmpty else { throw missing }
        return pages
    }

    func reveal(_ word: VocabularyTerm) {
        guard let document, let view, view.document === document, word.page > 0, word.page <= document.pageCount,
              let page = document.page(at: word.page - 1) else { return }
        let text = (page.string ?? "") as NSString
        let sentence = text.range(of: word.example, options: .caseInsensitive)
        let within = sentence.location == NSNotFound ? NSRange(location: 0, length: text.length) : sentence
        let components = word.term.split(separator: " ").map { part in
            part.map { character -> String in
                switch character {
                case "-": return #"[-‐‑]\s*"#
                case "'": return "['’]"
                default: return NSRegularExpression.escapedPattern(for: String(character))
                }
            }.joined(separator: #"(?:[-‐]\h*\R\h*)?"#)
        }
        let pattern = #"(?<![\p{L}\p{N}])"# + components.joined(separator: #"\s+"#) + #"(?![\p{L}\p{N}])"#
        let match = text.range(of: pattern, options: [.caseInsensitive, .regularExpression], range: within)
        if match.location != NSNotFound, let selection = page.selection(for: match) {
            view.setCurrentSelection(selection, animate: true)
            view.go(to: selection)
        } else {
            view.go(to: page)
        }
    }
}
