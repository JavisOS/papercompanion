import Combine
import Foundation

@MainActor
final class ExplanationModel: ObservableObject {
    typealias PaperSearch = @MainActor (ExplanationMessage) async throws -> [ExplanationPaperExcerpt]

    static let maximumQuestionLength = 6_000
    static let maximumQuoteLength = 12_000

    @Published var draft = ""
    @Published var includePaperContext = false
    @Published var includeWebSearch = false
    @Published var error: String?
    @Published private(set) var messages: [ExplanationMessage] = []
    @Published private(set) var quote: ExplanationQuote?
    @Published private(set) var documentID: UUID?
    @Published private(set) var entryID: UUID?
    @Published private(set) var isSending = false
    @Published private(set) var isCompactingHistory = false
    @Published private(set) var isSearchingPaper = false
    @Published private(set) var isSearchingWeb = false
    @Published private(set) var annotationMessageID: UUID?
    @Published private(set) var historyDirectory: URL
    @Published private(set) var historyAvailable = true

    private let paperStore: PaperStore
    private let api: PaperAPI
    private var history: ExplanationStore
    private var compaction: ExplanationCompaction?
    private var lastCompactionCheckpoint: UUID?
    private var activeQuestionID: UUID?
    private var activeUsage: ExplanationTurnUsage?
    private var replyTask: Task<Void, Never>?
    private var replyID: UUID?
    private var annotationTask: Task<Void, Never>?
    private var annotationID: UUID?

    init(store: PaperStore, api: PaperAPI, historyDirectory: URL? = nil) {
        paperStore = store
        self.api = api
        let history = ExplanationStore(store: store, directory: historyDirectory)
        self.history = history
        self.historyDirectory = history.directory
    }

    deinit {
        replyTask?.cancel()
        annotationTask?.cancel()
    }

    var isMakingAnnotation: Bool { annotationMessageID != nil }

    var canSend: Bool {
        documentID != nil && historyAvailable && !isSending && !isMakingAnnotation
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canRetry: Bool {
        documentID != nil && historyAvailable && !isSending && !isMakingAnnotation && messages.last?.role == .question
    }

    var canRetryWithoutWebSearch: Bool { canRetry && messages.last?.webSearchRequested == true }

    func open(documentID: UUID?, entryID: UUID?) {
        guard documentID != self.documentID || entryID != self.entryID else { return }
        cancelReply()
        cancelAnnotation()
        self.documentID = documentID
        self.entryID = entryID
        draft = ""
        includePaperContext = false
        includeWebSearch = false
        quote = nil
        loadHistory()
    }

    func setQuote(_ quote: ExplanationQuote?) {
        guard documentID != nil else { return }
        self.quote = quote
    }

    func send(config: APIConfiguration, key: String, historyRounds: Int = ExplanationContextOptions.defaultHistoryRounds,
              compactHistory: Bool = false, paperSearch: PaperSearch? = nil, webSearch: Bool = false) {
        guard canSend else { return }
        do {
            let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            try Self.validateQuestion(text, quote: quote)
            let question = ExplanationMessage(role: .question, text: text, quote: quote,
                                              searchedPaper: paperSearch != nil ? true : nil,
                                              webSearchRequested: webSearch ? true : nil)
            try save(messages + [question])
            draft = ""
            quote = nil
            includePaperContext = false
            includeWebSearch = false
            startReply(to: question, config: config, key: key, historyRounds: historyRounds,
                       compactHistory: compactHistory, paperSearch: paperSearch, webSearch: webSearch)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func retryLastQuestion(config: APIConfiguration, key: String,
                           historyRounds: Int = ExplanationContextOptions.defaultHistoryRounds,
                           compactHistory: Bool = false, paperSearch: PaperSearch? = nil, withoutWebSearch: Bool = false) {
        guard canRetry, let question = messages.last else { return }
        startReply(to: question, config: config, key: key, historyRounds: historyRounds,
                   compactHistory: compactHistory, paperSearch: question.searchedPaper == true ? paperSearch : nil,
                   webSearch: !withoutWebSearch && question.webSearchRequested == true)
    }

    func cancelReply() {
        replyTask?.cancel()
        recordFailedUsage()
        finishReply()
    }

    private func finishReply() {
        replyTask = nil
        replyID = nil
        activeQuestionID = nil
        activeUsage = nil
        isSending = false
        isCompactingHistory = false
        isSearchingPaper = false
        isSearchingWeb = false
    }

    func delete(_ messageID: UUID) {
        guard messages.contains(where: { $0.id == messageID }) else { return }
        do {
            let remaining = messages.filter { $0.id != messageID }
            if let compaction, compaction.coveredCount(in: remaining) == nil {
                if let entryID { try history.removeCompaction(for: entryID) }
                self.compaction = nil
            }
            try save(remaining)
            cancelReply()
            cancelAnnotation()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func clearHistory() {
        do {
            try save([])
            resetCompaction()
            cancelReply()
            cancelAnnotation()
            historyAvailable = true
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func removeHistory(for entryID: UUID) throws {
        try history.remove(for: entryID)
        if self.entryID == entryID {
            cancelReply()
            cancelAnnotation()
            messages = []
            resetCompaction()
            historyAvailable = true
            error = nil
        }
    }

    func changeHistoryDirectory(to directory: URL?, persist: () throws -> Void) throws {
        guard !isSending && !isMakingAnnotation else {
            throw ReaderError.message("请等待当前回答或批注生成完成，再更改对话记录位置。")
        }
        let next = ExplanationStore(store: paperStore, directory: directory)
        if next.directory.standardizedFileURL == history.directory.standardizedFileURL {
            try persist()
            return
        }
        let oldCopiesRemoved = try history.migrate(to: next, persist: persist)
        history = next
        historyDirectory = next.directory
        if entryID != nil { loadHistory() }
        if !oldCopiesRemoved, error == nil {
            error = "对话记录已迁移，旧文件夹有一些未能清理的副本。"
        }
    }

    func makeAnnotation(
        for message: ExplanationMessage, config: APIConfiguration, key: String, completion: @escaping (String) -> Void
    ) {
        guard documentID != nil, !isMakingAnnotation, !isSending, message.role == .answer,
              let saved = messages.first(where: { $0.id == message.id }),
              let quote = saved.quote, !quote.placements.isEmpty else { return }
        let question = messages.first { $0.id == saved.questionID }?.text ?? ""
        let operation = UUID()
        annotationID = operation
        annotationMessageID = saved.id
        error = nil
        annotationTask = Task { [weak self, api] in
            do {
                let note = try await api.explanationAnnotation(question: question, answer: saved.text, quote: quote,
                                                              config: config, key: key)
                try Task.checkCancellation()
                guard let self, annotationID == operation else { return }
                finishAnnotation()
                completion(note)
            } catch {
                guard let self, annotationID == operation else { return }
                finishAnnotation()
                if !(error is CancellationError) { self.error = error.localizedDescription }
            }
        }
    }

    private func startReply(to question: ExplanationMessage, config: APIConfiguration, key: String,
                            historyRounds: Int, compactHistory: Bool, paperSearch: PaperSearch?, webSearch: Bool) {
        let operation = UUID()
        let conversation = messages
        let context = PaperAPI.explanationHistorySplit(conversation, historyRounds: historyRounds)
        let reference = context.recent.reversed().first(where: { $0.role == .question && $0.quote != nil })?.quote
        replyID = operation
        activeQuestionID = question.id
        isSending = true
        error = nil
        replyTask = Task { [weak self, api] in
            do {
                guard let self else { return }
                var excerpts: [ExplanationPaperExcerpt] = []
                if let paperSearch {
                    isSearchingPaper = true
                    excerpts = try await paperSearch(question)
                    try Task.checkCancellation()
                    guard replyID == operation else { return }
                    isSearchingPaper = false
                }
                let summary = if compactHistory, historyRounds > 0 {
                    try await compactOlderHistory(context.older, config: config, key: key, operation: operation)
                } else { nil as String? }
                try Task.checkCancellation()
                if activeUsage == nil {
                    activeUsage = ExplanationTurnUsage(answer: nil, compaction: nil, performedCompaction: false,
                                                       compactionCheckpoint: nil)
                }
                activeUsage?.performedAnswer = true
                isSearchingWeb = webSearch
                let answer = try await api.explainWithUsage(conversation: context.recent, config: config, key: key,
                                                            historyRounds: historyRounds, compactedHistory: summary,
                                                            paperContext: excerpts, webSearch: webSearch)
                try Task.checkCancellation()
                guard replyID == operation else { return }
                activeUsage?.answer = answer.usage
                let pages = paperSearch.map { _ in Array(Set(excerpts.map(\.page))).sorted() }
                let message = ExplanationMessage(role: .answer, text: answer.text, quote: reference, questionID: question.id,
                                                 usage: activeUsage, paperContextPages: pages, webSources: answer.webSources)
                try save(messages + [message])
                finishReply()
            } catch {
                guard let self, replyID == operation else { return }
                if let failure = error as? ExplanationAPIFailure { activeUsage?.answer = failure.usage }
                recordFailedUsage()
                finishReply()
                if !(error is CancellationError) { self.error = error.localizedDescription }
            }
        }
    }

    private func recordFailedUsage() {
        guard let activeUsage, let index = messages.firstIndex(where: { $0.id == activeQuestionID }) else { return }
        var updated = messages
        updated[index].failedAttempts = (updated[index].failedAttempts ?? []) + [activeUsage]
        try? save(updated)
    }

    private func compactOlderHistory(_ older: [ExplanationMessage], config: APIConfiguration, key: String,
                                     operation: UUID) async throws -> String? {
        guard !older.isEmpty else { return nil }
        let coveredCount: Int
        if let compaction {
            // A larger history setting can temporarily bring summarized messages back into the verbatim window.
            guard let count = compaction.coveredCount(in: older) else { return nil }
            coveredCount = count
        } else {
            coveredCount = 0
        }
        let previousSummary = compaction?.text
        guard !ExplanationWebAPI.isSearchOnlyModel(config.model) else { return previousSummary }
        let completed = older.indices.dropFirst().filter { index in
            let question = older[index - 1]
            let answer = older[index]
            return question.role == .question && answer.role == .answer && answer.questionID == question.id
        }
        let rounds = PaperAPI.explanationCompactionRounds
        let pending = completed.filter { $0 >= coveredCount }.prefix(rounds)
        guard pending.count == rounds, let lastCoveredIndex = pending.last, let newestOlderIndex = completed.last else {
            return previousSummary
        }
        if let lastCompactionCheckpoint, let checkpoint = messages.firstIndex(where: { $0.id == lastCompactionCheckpoint }),
           completed.lazy.filter({ $0 > checkpoint }).prefix(rounds).count < rounds {
            return previousSummary
        }
        let checkpoint = older[newestOlderIndex].id
        let batch = pending.flatMap { [older[$0 - 1], older[$0]] }
        lastCompactionCheckpoint = checkpoint
        activeUsage = ExplanationTurnUsage(answer: nil, compaction: nil, performedCompaction: true,
                                           performedAnswer: false, compactionCheckpoint: checkpoint)

        isCompactingHistory = true
        defer {
            if replyID == operation { isCompactingHistory = false }
        }
        do {
            let result = try await api.compactExplanationHistoryWithUsage(previousSummary: previousSummary, messages: batch,
                                                                          config: config, key: key)
            try Task.checkCancellation()
            guard replyID == operation else { throw CancellationError() }
            activeUsage?.compaction = result.usage
            let compaction = ExplanationCompaction(text: result.text, covering: older.prefix(lastCoveredIndex + 1),
                                                  attemptedThroughAnswerID: checkpoint)
            if let entryID { try? history.saveCompaction(compaction, for: entryID) }
            self.compaction = compaction
            return result.text
        } catch {
            try Task.checkCancellation()
            guard replyID == operation else { throw CancellationError() }
            activeUsage?.compaction = (error as? ExplanationAPIFailure)?.usage
            return previousSummary
        }
    }

    private func cancelAnnotation() {
        annotationTask?.cancel()
        finishAnnotation()
    }

    private func finishAnnotation() {
        annotationTask = nil
        annotationID = nil
        annotationMessageID = nil
    }

    private func loadHistory() {
        error = nil
        historyAvailable = true
        messages = []
        resetCompaction()
        if let entryID {
            do {
                messages = try history.load(for: entryID)
                if let cached = history.loadCompaction(for: entryID) {
                    if cached.coveredCount(in: messages) != nil {
                        compaction = cached
                    } else {
                        try? history.removeCompaction(for: entryID)
                    }
                }
                lastCompactionCheckpoint = messages.reversed().lazy.compactMap { message in
                    message.usage?.compactionCheckpoint ?? message.failedAttempts?.reversed().compactMap(\.compactionCheckpoint).first
                }.first ?? compaction?.attemptedThroughAnswerID
            } catch {
                historyAvailable = false
                self.error = "无法读取此论文的对话记录。\n" + error.localizedDescription
            }
        }
    }

    private func resetCompaction() {
        compaction = nil
        lastCompactionCheckpoint = nil
    }

    private func save(_ updated: [ExplanationMessage]) throws {
        if let entryID { try history.save(updated, for: entryID) }
        messages = updated
    }

    private static func validateQuestion(_ text: String, quote: ExplanationQuote?) throws {
        guard text.count <= maximumQuestionLength else {
            throw ReaderError.message("问题最多可输入 \(maximumQuestionLength) 字，请缩短后发送。")
        }
        if let quote, quote.text.count > maximumQuoteLength {
            throw ReaderError.message("引用最多可包含 \(maximumQuoteLength) 字，请缩小 PDF 选区。")
        }
    }
}
