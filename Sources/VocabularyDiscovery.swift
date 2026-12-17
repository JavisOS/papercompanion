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
    @Published private(set) var documentID = UUID()
    @Published private(set) var progress: VocabularyIndex.Progress?
    static let batchLimits = [VocabularyExtraction.characterLimit, 6_000, 3_000, VocabularyIndex.pieceLimit]
    @Published private(set) var batchLimit = VocabularyExtraction.characterLimit
    @Published private(set) var scannedPages = 0
    private var index: VocabularyIndex?
    private var indexing: Task<Void, Never>?
    var pageCount: Int { document?.pageCount ?? 0 }
    var hasLegacyRounds: Bool { rounds.contains { !$0.selection && $0.sourceIDs == nil } }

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

    deinit {
        request?.cancel()
        indexing?.cancel()
    }

    func open(_ newDocument: PDFDocument?, scope: VocabularyScope? = nil) {
        guard document !== newDocument || newDocument == nil || self.scope != scope else { return }
        cancel()
        if scope == nil || self.scope != scope || newDocument == nil {
            batchLimit = VocabularyExtraction.characterLimit
        }
        document = newDocument
        hasSelection = false
        invalidateIndex()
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
        if historyUnavailable { invalidateIndex() }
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
        updateProgress()
    }

    private func invalidateIndex() {
        indexing?.cancel()
        indexing = nil
        index = nil
        progress = nil
        scannedPages = 0
        documentID = UUID()
    }

    /// Invoked when the vocabulary pane is visible. No credential or API access.
    func prepareIndex() async {
        guard !historyUnavailable, index == nil, let document else { return }
        if let indexing {
            await indexing.value
            return
        }
        let id = documentID
        var legacyRounds: [Int] = []
        // Only a PDF backed by the same content hash can reproduce old samples.
        // A project's main file path does not identify the old PDF revision.
        if case .pdf = scope {
            for (number, item) in rounds.filter({ !$0.selection }).enumerated()
                where item.sourceIDs == nil && !item.truncated {
                legacyRounds.append(number)
            }
        }
        let task = Task { @MainActor [weak self] in
            defer { if self?.documentID == id { self?.indexing = nil } }
            do {
                let built = try await VocabularyIndex.build(document, legacyRounds: legacyRounds) { page in
                    if self?.documentID == id { self?.scannedPages = page }
                }
                guard let self, documentID == id, !Task.isCancelled else { return }
                index = built
                updateProgress()
            } catch is CancellationError {
                return
            } catch {
                if self?.documentID == id { self?.errorMessage = error.localizedDescription }
            }
        }
        indexing = task
        await task.value
    }

    func setBatchLimit(_ limit: Int) {
        guard !busy, !needsSave, !historyUnavailable, Self.batchLimits.contains(limit),
              batchLimit != limit, progress?.next != nil else { return }
        batchLimit = limit
        updateProgress()
    }

    private func updateProgress() {
        guard let index else { return }
        var covered = Set<String>()
        var truncated: [[String]] = []
        for round in rounds where !round.selection && round.reselectedFrom == nil {
            guard let ids = round.sourceIDs else { continue }
            if round.truncated { truncated.append(ids) }
            else { covered.formUnion(ids) }
        }
        progress = index.progress(covered: covered, truncated: truncated, includeLegacy: hasLegacyRounds,
                                  characterLimit: batchLimit)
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

    func identify(selectionOnly: Bool, criteria: VocabularyCriteria = VocabularyCriteria()) {
        guard !busy, !historyUnavailable, !needsSave, let document else { return }
        if !selectionOnly, progress == nil {
            busy = true
            request = Task { [weak self] in
                await self?.prepareIndex()
                guard let self, !Task.isCancelled, self.document === document else { return }
                busy = false
                request = nil
                if progress != nil { submit(document, selectionOnly: false, criteria: criteria) }
            }
        } else {
            submit(document, selectionOnly: selectionOnly, criteria: criteria)
        }
    }

    func replayBatch(for round: VocabularyRound) -> VocabularyIndex.Batch? {
        guard !round.selection, let ids = round.sourceIDs, let pages = round.sourcePages else { return nil }
        return index?.replay(sourceIDs: ids, pages: pages)
    }

    func reselect(roundID: UUID, documentID: UUID, criteria: VocabularyCriteria) {
        guard self.documentID == documentID, !busy, !historyUnavailable, !needsSave, let document,
              let original = rounds.first(where: { $0.id == roundID }),
              let batch = replayBatch(for: original) else { return }
        submit(document, selectionOnly: false, criteria: criteria, replay: batch, originalID: roundID)
    }

    private func submit(_ document: PDFDocument, selectionOnly: Bool, criteria: VocabularyCriteria,
                        replay: VocabularyIndex.Batch? = nil, originalID: UUID? = nil) {
        let batch = selectionOnly ? nil : (replay ?? progress?.next)
        // Check at the request boundary as well as in the UI, before reading the key.
        guard selectionOnly || batch != nil else { return }
        errorMessage = nil
        let config: APIConfiguration
        let key: String
        let pages: [Int: String]
        do {
            try history?.checkUnchanged()
            pages = try batch?.pages ?? selectedPages(in: document)
            (config, key) = try credential()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        let exclusions = selectionOnly || replay != nil ? [] : terms.map(\.term)
        busy = true
        request = Task { [weak self, api] in
            do {
                try Task.checkCancellation()
                let result = try await VocabularyExtraction.discover(
                    pages: pages, configuration: config, key: key, api: api, selection: selectionOnly,
                    excluding: exclusions, criteria: criteria
                )
                try Task.checkCancellation()
                guard let self, self.document === document else { return }
                // A valid empty result still covers the passages sent to the model.
                let item = VocabularyRound(id: UUID(), date: Date(), selection: selectionOnly,
                                           truncated: result.truncated, words: result.words,
                                           usage: result.usage, excludedTermCount: result.excludedTermCount,
                                           sourceIDs: batch?.sourceIDs, sourcePages: pages.keys.sorted(),
                                           criteria: selectionOnly ? nil : criteria, reselectedFrom: originalID)
                display(rounds + [item])
                saveHistory()
            } catch {
                guard !Task.isCancelled, let self, self.document === document else { return }
                if let failure = error as? PaperAPI.BatchFailure {
                    // Only re-plan locally. A timed-out request may already have been billed.
                    let advice: String
                    if replay != nil {
                        advice = "重选会发送原批次。可以改选一小段查词。"
                    } else if let batch, let smaller = Self.batchLimits.first(where: { $0 < batch.characterCount }) {
                        batchLimit = smaller
                        updateProgress()
                        advice = "已缩小下一批，点击识别按钮再试。"
                    } else if selectionOnly {
                        advice = "可以选短一点再试。"
                    } else {
                        advice = "可稍后重试，或选一小段查词。"
                    }
                    errorMessage = failure.localizedDescription + advice + "\n进度未变，未自动重试。服务商可能已计费。"
                } else if let usage = (error as? ExplanationAPIFailure)?.usage {
                    errorMessage = error.localizedDescription + "\n本次请求 · " + ExplanationTokenUsage.summary(usage)
                } else {
                    errorMessage = error.localizedDescription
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
