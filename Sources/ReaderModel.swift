import AppKit
import Combine
import CryptoKit
import PDFKit
import SwiftUI
import Translation
import UniformTypeIdentifiers

enum ReaderPanel: String, CaseIterable, Identifiable {
    case translation = "翻译"
    case notes = "批注"
    case explanation = "解释"
    case vocabulary = "词汇"
    var id: Self { self }
}

struct OpenPaper {
    let id: UUID
    let url: URL
    let title: String
    let entryID: UUID?
    let version: FileVersion
    let document: PDFDocument
    let fileState: PaperFileState?
    let contentHash: Data?
    let followsPath: Bool

    init(id: UUID = UUID(), url: URL, title: String, entryID: UUID?, version: FileVersion, document: PDFDocument,
         fileState: PaperFileState? = nil, contentHash: Data? = nil, followsPath: Bool = false) {
        self.id = id
        self.url = url
        self.title = title
        self.entryID = entryID
        self.version = version
        self.document = document
        self.fileState = fileState
        self.contentHash = contentHash
        self.followsPath = followsPath
    }
}

struct ReaderNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

struct MissingPaper {
    let entry: PaperEntry
    let contentMismatch: Bool
}

struct PendingPaperRelink {
    let entry: PaperEntry
    let url: URL
    let contentHash: Data
}

struct SelectionJob {
    let id: UUID
    let blocks: [PDFSelectionLayout.Block]
}

@MainActor
final class ReaderModel: ObservableObject {
    @Published private(set) var library: [PaperEntry] = []
    @Published private(set) var current: OpenPaper?
    @Published private(set) var marks: [PaperMark] = []
    @Published private var annotationUndo: [PaperAnnotationUndo] = []
    @Published private(set) var classifying: Set<UUID> = []
    @Published private(set) var pageNumber = 0
    @Published private(set) var zoomPercent = 100
    @Published private(set) var searchStatus = ""
    @Published private(set) var fileRefreshNotice: String?
    @Published private(set) var hasPDFSelection = false
    @Published var panel = ReaderPanel.translation {
        didSet {
            guard panel != oldValue else { return }
            if panel == .vocabulary || panel == .explanation {
                readerTranslation.leaveTranslationPane()
                if panel == .explanation { captureExplanationQuote(pdfView?.currentSelection) }
            } else if oldValue == .explanation || oldValue == .vocabulary, panel == .translation {
                _ = readerTranslation.changeSelection(pdfView?.currentSelection)
            }
        }
    }
    @Published var showPanel = true
    @Published var pendingImport: PendingImport?
    @Published var missingPaper: MissingPaper?
    @Published var pendingRelink: PendingPaperRelink?
    @Published var notice: ReaderNotice?

    let store: PaperStore
    let readerTranslation: PDFSelectionTranslator
    let writingTranslation: PDFSelectionTranslator
    let vocabularyBook: VocabularyBook
    let explanation: ExplanationModel
    private let translationSettings: ReaderTranslationPreferences
    private let api: PaperAPI
    private var translationChanges: AnyCancellable?
    private let readingPositions: ReadingPositionTracker
    private var paperFileWatcher: PaperFileWatcher?
    private var fileRefreshTask: Task<Void, Never>?
    private var editingAnnotation = false
    private weak var pdfView: PDFView?
    private var annotationObjects: [UUID: [(PDFPage, PDFAnnotation)]] = [:]
    private var temporaryRevisionMarks: [Data: [PaperMark]] = [:]
    private var searchMatches: [PDFSelection] = []
    private var searchIndex = 0

    init(store: PaperStore = .appStore(), credentials: PaperCredentials = KeychainCredentials(), api: PaperAPI = PaperAPI()) {
        self.store = store
        self.api = api
        let loaded = Result { try store.preferences() }
        let settings = ReaderTranslationPreferences((try? loaded.get()) ?? ReaderPreferences(),
                                                    store: store, credentials: credentials)
        translationSettings = settings
        vocabularyBook = VocabularyBook(directory: store.directory)
        readerTranslation = PDFSelectionTranslator(settings: settings, api: api)
        writingTranslation = PDFSelectionTranslator(settings: settings, api: api)
        explanation = ExplanationModel(store: store, api: api,
                                       historyDirectory: settings.value.explanationFolder.map { URL(fileURLWithPath: $0, isDirectory: true) })
        readingPositions = ReadingPositionTracker(store: store)
        translationChanges = readerTranslation.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        do {
            library = try store.entries()
            migrateLegacyLocations()
            _ = try loaded.get()
        } catch {
            showError(error, title: "读取本机资料时出错")
        }
    }

    var categories: [String] {
        Array(Set(library.map(\.category))).sorted {
            if $0 == "未分类" { return false }
            if $1 == "未分类" { return true }
            return $0.localizedStandardCompare($1) == .orderedAscending
        }
    }

    var pageCount: Int { current?.document.pageCount ?? 0 }
    var preferences: ReaderPreferences { readerTranslation.preferences }
    var selectionText: String { readerTranslation.selectionText }
    var translation: String { readerTranslation.translation }
    var translating: Bool { readerTranslation.translating }
    var translationError: String? { readerTranslation.translationError }
    var isAPIConfigured: Bool { readerTranslation.isAPIConfigured }

    func pickPDF() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择 PDF"
        panel.begin { [weak self] result in
            guard result == .OK, let url = panel.url else { return }
            Task { @MainActor in self?.requestImport(url) }
        }
    }

    func requestImport(_ url: URL) {
        guard url.isFileURL, url.pathExtension.lowercased() == "pdf" else {
            showError(ReaderError.message("请选择本机的 PDF 文件。"))
            return
        }
        pendingImport = PendingImport(url: url.standardizedFileURL)
    }

    func importPaper(_ url: URL, choice: ImportChoice, followsPath: Bool = false) {
        pendingImport = nil
        do {
            let url = url.resolvingSymlinksInPath()
            let initialState = PaperFileState(at: url)
            let (document, temporaryHash) = try readPDFSnapshot(url, includingHash: choice == .temporary)
            let version = try FileVersion(url: url)
            let title = titleFor(document, at: url)
            if choice == .temporary {
                try verifyPDFState(initialState, at: url)
                open(OpenPaper(url: url, title: title, entryID: nil, version: version, document: document,
                               fileState: initialState, contentHash: temporaryHash, followsPath: followsPath))
                return
            }

            var imported = PaperEntry(title: title, path: url.path)
            let importedState = try imported.rememberLocation(url)
            guard initialState == importedState else { throw changedPDFError }
            try verifyPDFState(importedState, at: url)
            var saved = library
            let matches = saved.firstIndex { candidate in
                if candidate.matchesFileIdentity(of: imported) || (candidate.followsPath == true && candidate.path == imported.path) {
                    return true
                }
                if candidate.contentHash == imported.contentHash {
                    return candidate.path == imported.path
                }
                guard candidate.contentHash == nil,
                      case let .found(location, _, _) = candidate.lookupLocation() else { return false }
                return location == url
            }
            var entry: PaperEntry
            if let index = matches {
                entry = saved[index]
                entry.useVerifiedLocation(of: imported)
                if followsPath { entry.followsPath = true }
                saved[index] = entry
            } else {
                entry = imported
                if followsPath { entry.followsPath = true }
                saved.append(entry)
            }
            if saved != library { try persistLibrary(saved) }
            open(OpenPaper(url: url, title: entry.title, entryID: entry.id, version: version, document: document,
                           fileState: importedState, contentHash: entry.contentHash))
            if choice == .classify { classify(entry) }
        } catch {
            showError(error, title: "无法导入 PDF")
        }
    }

    func openEntry(_ entry: PaperEntry) {
        guard let entry = library.first(where: { $0.id == entry.id }) else { return }
        do {
            guard let paper = try readLibraryPaper(entry) else { return }
            open(paper)
        } catch {
            showError(error, title: "无法打开 PDF")
        }
    }

    func locate(_ entry: PaperEntry) {
        missingPaper = nil
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.pdf]
        picker.prompt = "重新关联"
        picker.message = "请选择原来的 PDF。选择内容不同的文件会要求确认。"
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.begin { [weak self] result in
            guard result == .OK, let url = picker.url else { return }
            Task { @MainActor in self?.relink(entry, to: url) }
        }
    }

    func relink(_ entry: PaperEntry, to url: URL) {
        associate(entry, with: url, approvedHash: nil)
    }

    func confirmRelink(_ request: PendingPaperRelink) {
        pendingRelink = nil
        associate(request.entry, with: request.url, approvedHash: request.contentHash)
    }

    private func associate(_ entry: PaperEntry, with url: URL, approvedHash: Data?) {
        guard let index = library.firstIndex(where: { $0.id == entry.id }) else { return }
        do {
            let url = url.resolvingSymlinksInPath()
            let existing = library[index]
            var replacement = existing
            let verifiedState = try replacement.rememberLocation(url)
            let document = try readPDF(url)
            let version = try FileVersion(url: url)
            try verifyPDFState(verifiedState, at: url)
            if let approvedHash {
                guard replacement.contentHash == approvedHash, existing.contentHash == entry.contentHash else {
                    throw ReaderError.message("文件或论文记录已变化，请重新选择要关联的 PDF。")
                }
            } else if let previousHash = existing.contentHash, let newHash = replacement.contentHash, newHash != previousHash {
                pendingRelink = PendingPaperRelink(entry: existing, url: url, contentHash: newHash)
                return
            }
            var saved = library
            saved[index] = replacement
            try persistLibrary(saved)
            missingPaper = nil
            open(OpenPaper(url: url, title: saved[index].title, entryID: entry.id,
                           version: version, document: document, fileState: verifiedState, contentHash: replacement.contentHash))
        } catch {
            showError(error, title: "无法关联 PDF")
        }
    }

    func removeEntry(_ id: UUID) {
        let followedPath = library.first { $0.id == id }?.followsPath == true
        do {
            try persistLibrary(library.filter { $0.id != id })
            if let paper = current, paper.entryID == id {
                _ = readingPositions.open(entryID: nil, document: paper.document)
                let temporary = OpenPaper(url: paper.url, title: paper.title, entryID: nil,
                                          version: paper.version, document: paper.document,
                                          fileState: paper.fileState, contentHash: paper.contentHash,
                                          followsPath: followedPath)
                current = temporary
                watchOpenPaper(temporary)
                explanation.open(documentID: temporary.id, entryID: nil)
            }
            try store.removeReadingPosition(for: id)
            try store.removeMarks(for: id)
            try explanation.removeHistory(for: id)
        } catch {
            showError(error, title: "移除记录时出错")
        }
    }

    func setCategory(_ label: String, on id: UUID) {
        do {
            try updateCategory(label, id: id)
        } catch {
            showError(error, title: "无法保存分类")
        }
    }

    func classify(_ entry: PaperEntry) {
        guard !classifying.contains(entry.id), let entry = library.first(where: { $0.id == entry.id }) else { return }
        do {
            let config = preferences.api
            let key = try translationSettings.requiredKey(config)
            let document: PDFDocument
            if let current, current.entryID == entry.id {
                document = current.document
            } else {
                guard let paper = try readLibraryPaper(entry) else { return }
                document = paper.document
            }
            let entry = library.first(where: { $0.id == entry.id }) ?? entry
            let excerpt = String((0..<min(2, document.pageCount))
                .compactMap { document.stringAtPage($0) }
                .joined(separator: "\n\n").prefix(4_000))
            let existing = categories
            classifying.insert(entry.id)
            Task {
                defer { classifying.remove(entry.id) }
                do {
                    let category = try await api.classify(title: entry.title, excerpt: excerpt,
                        existing: existing, config: config, key: key)
                    guard library.contains(where: { $0.id == entry.id && $0.path == entry.path && $0.category == entry.category }) else {
                        return
                    }
                    try updateCategory(category, id: entry.id)
                } catch {
                    showError(error, title: "自动分类未完成")
                }
            }
        } catch {
            showError(error, title: "自动分类未完成")
        }
    }

    func reload() {
        _ = refreshOpenPaper(automatic: false)
    }

    func setEditingAnnotation(_ editing: Bool) {
        guard editing != editingAnnotation else { return }
        editingAnnotation = editing
        if editing { fileRefreshTask?.cancel() }
        else { scheduleFileRefresh() }
    }

    var followsCurrentPDFPath: Bool {
        guard let current else { return false }
        if let id = current.entryID { return library.first { $0.id == id }?.followsPath == true }
        return current.followsPath
    }

    func setFollowsPDFPath(_ enabled: Bool, for id: UUID?) {
        do {
            if let id {
                guard let index = library.firstIndex(where: { $0.id == id }) else { return }
                var entry = library[index]
                entry.followsPath = enabled ? true : nil
                try updateEntry(entry, at: index)
            } else if let paper = current, paper.entryID == nil {
                current = OpenPaper(id: paper.id, url: paper.url, title: paper.title, entryID: nil, version: paper.version,
                                    document: paper.document, fileState: paper.fileState, contentHash: paper.contentHash,
                                    followsPath: enabled)
            }
            if current?.entryID == id, !refreshOpenPaper(automatic: true) { scheduleFileRefresh() }
        } catch {
            showError(error, title: "无法更改 PDF 跟踪方式")
        }
    }

    func revealCurrentFile() {
        if let url = current?.url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    func saveAnnotatedCopy() {
        guard let paper = current else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = paper.url.deletingPathExtension().lastPathComponent + " · 已批注.pdf"
        panel.prompt = "导出"
        panel.begin { [weak self] result in
            guard result == .OK, let target = panel.url else { return }
            Task { @MainActor in
                if target.standardizedFileURL.resolvingSymlinksInPath() == paper.url.standardizedFileURL.resolvingSymlinksInPath() {
                    self?.showError(ReaderError.message("请选择另一个文件名，以便保留原 PDF。"))
                } else if !paper.document.write(to: target) {
                    self?.showError(ReaderError.message("无法写入导出的 PDF。"))
                }
            }
        }
    }

    func attach(_ view: PDFView) {
        guard view.document === current?.document else { return }
        pdfView = view
        readerTranslation.vocabulary.attach(view)
        readingPositions.attach(view)
        refreshPDFState(from: view)
    }

    func detach(_ view: PDFView) {
        readingPositions.detach(view)
        if pdfView === view { pdfView = nil }
    }

    func refreshPDFState(from view: PDFView) {
        guard view.document === current?.document, let doc = view.document else {
            return
        }
        readingPositions.viewportDidChange(view)
        let page = view.currentPage.map { doc.index(for: $0) + 1 } ?? 1
        if pageNumber != page { pageNumber = page }
        let scale = view.scaleFactor
        if scale.isFinite && scale > 0 && scale < 100 {
            let rounded = Int((scale * 100).rounded())
            if rounded != zoomPercent { zoomPercent = rounded }
        }
    }

    func previousPage() { pdfView?.goToPreviousPage(nil) }
    func nextPage() { pdfView?.goToNextPage(nil) }
    func zoomIn() { pdfView?.zoomIn(nil) }
    func zoomOut() { pdfView?.zoomOut(nil) }
    func fitPage() { pdfView?.autoScales = true }

    func goToPage(_ number: Int) {
        guard number > 0, number <= pageCount, let page = current?.document.page(at: number - 1) else { return }
        pdfView?.go(to: page)
    }

    func find(_ query: String) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchMatches = query.isEmpty ? [] : (current?.document.findString(query, withOptions: .caseInsensitive) ?? [])
        searchIndex = 0
        pdfView?.highlightedSelections = searchMatches.isEmpty ? nil : searchMatches
        if searchMatches.isEmpty {
            searchStatus = query.isEmpty ? "" : "无结果"
        } else {
            showSearchMatch()
        }
    }

    func nextMatch() {
        guard !searchMatches.isEmpty else { return }
        searchIndex = (searchIndex + 1) % searchMatches.count
        showSearchMatch()
    }

    func changeSelection(from view: PDFView) {
        guard let current, view.document === current.document else { return }
        let selected = !(view.currentSelection?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasPDFSelection != selected { hasPDFSelection = selected }
        readerTranslation.vocabulary.selectionChanged(in: view)
        if panel == .vocabulary { return }
        if panel == .explanation {
            captureExplanationQuote(view.currentSelection)
            return
        }
        if readerTranslation.changeSelection(view.currentSelection), !selectionText.isEmpty { panel = .translation }
    }

    func setSelectedText(_ source: String) {
        if readerTranslation.setSelectedText(source), !selectionText.isEmpty { panel = .translation }
    }

    func setMode(_ mode: TranslationMode) { readerTranslation.setMode(mode) }

    func saveAPI(_ config: APIConfiguration, key: String) throws {
        try readerTranslation.saveAPI(config, key: key)
    }

    var isExplanationConfigured: Bool {
        let config = preferences.explanationAPI ?? preferences.api
        guard (try? config.checkedModel()) != nil,
              let account = try? config.credentialAccount() else { return false }
        return translationSettings.hasKey(for: account, explanation: preferences.explanationAPI != nil)
    }

    func saveExplanationSettings(config: APIConfiguration?, key: String, folder: URL?, historyRounds: Int,
                                 compactHistory: Bool) throws {
        guard !explanation.isSending && !explanation.isMakingAnnotation else {
            throw ReaderError.message("当前正在生成回答或批注，请稍后再保存解释设置。")
        }
        if let config, config != preferences.explanationAPI || !key.isEmpty {
            _ = try config.checkedModel()
            let account = try config.credentialAccount()
            let replacement = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if replacement.isEmpty {
                _ = try translationSettings.requiredKey(config, allowingInteraction: true, explanation: true)
            } else {
                guard replacement.rangeOfCharacter(from: .controlCharacters) == nil else {
                    throw ReaderError.message("API 密钥应为一行。")
                }
                try translationSettings.saveKey(replacement, for: account, explanation: true)
            }
        }
        var updated = preferences
        updated.explanationAPI = config
        updated.explanationFolder = folder?.standardizedFileURL.path
        updated.explanationHistoryRounds = ExplanationContextOptions.normalizedHistoryRounds(historyRounds)
        updated.explanationCompactionEnabled = compactHistory
        try explanation.changeHistoryDirectory(to: folder) {
            try translationSettings.save(updated)
        }
    }

    func authorizeExplanationKey(for config: APIConfiguration?) throws {
        _ = try translationSettings.keyForEndpoint(config ?? preferences.api, allowingInteraction: true,
                                                   explanation: config != nil)
    }

    func availableExplanationModels(_ config: APIConfiguration, key: String) async throws -> [String] {
        let secret = try translationSettings.modelListingKey(config, draft: key, explanation: true)
        return try await api.availableModels(config: config, key: secret)
    }

    func testExplanationAPI(config: APIConfiguration?, key: String) async throws -> String {
        let effective = config ?? preferences.api
        let typedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = try typedKey.isEmpty
            ? translationSettings.requiredKey(effective, allowingInteraction: true, explanation: config != nil)
            : typedKey
        guard secret.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw ReaderError.message("API 密钥应为一行。")
        }
        let question = ExplanationMessage(role: .question, text: "请用一句中文解释什么是摘要。")
        return try await api.explain(conversation: [question], config: effective, key: secret, historyRounds: 0)
    }

    func sendExplanation(retry: Bool = false, withoutWebSearch: Bool = false) {
        guard let paper = current else { return }
        do {
            let (config, key) = try explanationCredential()
            let rounds = preferences.resolvedExplanationHistoryRounds
            let compact = preferences.usesExplanationCompaction
            let search: ExplanationModel.PaperSearch = { [weak self] question in
                let quote = question.quote.flatMap { self?.canUseExplanationQuote($0) == true ? $0 : nil }
                return try await ExplanationPaperSearch.relatedExcerpts(in: paper.document, question: question.text, quote: quote)
            }
            if retry {
                explanation.retryLastQuestion(config: config, key: key, historyRounds: rounds,
                                              compactHistory: compact, paperSearch: search, withoutWebSearch: withoutWebSearch)
            } else {
                explanation.send(config: config, key: key, historyRounds: rounds, compactHistory: compact,
                                 paperSearch: explanation.includePaperContext ? search : nil,
                                 webSearch: explanation.includeWebSearch)
            }
        } catch {
            explanation.error = error.localizedDescription
        }
    }

    func canUseExplanationQuote(_ quote: ExplanationQuote) -> Bool {
        guard let paper = current, !quote.placements.isEmpty else { return false }
        if let hash = quote.contentHash { return currentContentHash == hash }
        return quote.fileVersion == paper.version
    }

    func goToExplanationQuote(_ quote: ExplanationQuote) {
        guard canUseExplanationQuote(quote), let point = quote.placements.first,
              let page = current?.document.page(at: point.page) else { return }
        pdfView?.go(to: point.bounds, on: page)
    }

    @discardableResult
    func addExplanationNote(_ text: String, on quote: ExplanationQuote, color: MarkColor = .yellow) -> Bool {
        guard canUseExplanationQuote(quote) else {
            explanation.error = "这条引用对应的 PDF 已更换。请在当前 PDF 上重新选中文字。"
            return false
        }
        return addHighlightedNote(text, excerpt: String(quote.text.prefix(260)), placements: quote.placements, color: color)
    }

    func makeExplanationNote(for message: ExplanationMessage) {
        guard let quote = message.quote, canUseExplanationQuote(quote) else { return }
        do {
            let (config, key) = try explanationCredential()
            let paperID = current?.id
            explanation.makeAnnotation(for: message, config: config, key: key) { [weak self] note in
                guard let self, self.current?.id == paperID else { return }
                _ = self.addExplanationNote(note, on: quote)
            }
        } catch {
            explanation.error = error.localizedDescription
        }
    }

    private func explanationCredential() throws -> (APIConfiguration, String) {
        let config = preferences.explanationAPI ?? preferences.api
        let key = try translationSettings.requiredKey(config, explanation: preferences.explanationAPI != nil)
        return (config, key)
    }

    private var currentContentHash: Data? {
        current?.contentHash
    }

    private func captureExplanationQuote(_ selection: PDFSelection?) {
        guard let current, let selection,
              let selectedText = selection.string, !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let text = PDFSelectionLayout(selection: selection).blocks.map { block in
            switch block {
            case .prose(let paragraph): paragraph
            case .formula(let formula): formula.text
            }
        }.joined(separator: "\n\n")
        guard !text.isEmpty else {
            explanation.setQuote(nil)
            return
        }
        guard text.count <= ExplanationModel.maximumQuoteLength else {
            explanation.setQuote(nil)
            explanation.error = "引用较长，请选取不超过 12,000 字的一段内容。"
            return
        }
        let placements = currentMarkPlacements()
        if !placements.isEmpty {
            explanation.setQuote(ExplanationQuote(text: text, placements: placements, fileVersion: current.version,
                                                  contentHash: currentContentHash))
        }
    }

    var canUndoAnnotation: Bool { !annotationUndo.isEmpty }

    func currentMarkPlacements() -> [MarkPlacement] {
        guard let paper = current, let selection = pdfView?.currentSelection else { return [] }
        return PaperAnnotationGeometry.placements(for: selection, in: paper.document)
    }

    func markSelection(as kind: MarkKind, color: MarkColor? = nil) {
        guard let text = pdfView?.currentSelection?.string, !normalizeSelection(text).isEmpty else {
            showError(ReaderError.message("请先在 PDF 上选中文字。"))
            return
        }
        let placements = currentMarkPlacements()
        guard !placements.isEmpty else { showError(ReaderError.message("无法标记当前选区。")); return }
        let mark = PaperMark(kind: kind, placements: placements, excerpt: String(normalizeSelection(text).prefix(260)), note: "", color: color)
        if addMark(mark) {
            pdfView?.clearSelection()
        }
    }

    @discardableResult
    func addHighlightedNote(_ text: String, excerpt: String, placements: [MarkPlacement], color: MarkColor = .yellow) -> Bool {
        guard let paper = current else { return false }
        let note = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return false }
        let ranges = placements.filter { PaperAnnotationGeometry.isValid($0, in: paper.document) }
        guard !ranges.isEmpty else {
            showError(ReaderError.message("这条引用没有可高亮的 PDF 位置。"))
            return false
        }
        return addMark(PaperMark(kind: .highlight, placements: ranges, excerpt: String(excerpt.prefix(260)), note: note, color: color))
    }

    func addNote(_ text: String) {
        guard let paper = current, let page = pdfView?.currentSelection?.pages.first ?? pdfView?.currentPage else { return }
        let region: CGRect
        let excerpt = normalizeSelection(pdfView?.currentSelection?.string ?? "")
        if let selection = pdfView?.currentSelection, !excerpt.isEmpty {
            let bounds = selection.bounds(for: page)
            region = CGRect(x: max(0, bounds.minX - 22), y: bounds.minY, width: 20, height: 20)
        } else {
            let bounds = page.bounds(for: .cropBox)
            let visible = pdfView?.convert(pdfView?.visibleRect ?? .zero, to: page) ?? bounds
            let intersection = bounds.intersection(visible)
            let anchor = intersection.isNull || intersection.isEmpty ? bounds : intersection
            region = CGRect(x: anchor.minX + 16, y: anchor.maxY - 38, width: 20, height: 20)
        }
        let placement = MarkPlacement(page: paper.document.index(for: page), bounds: region)
        guard addMark(PaperMark(kind: .note, placements: [placement], excerpt: String(excerpt.prefix(260)), note: text)) else { return }
        pdfView?.clearSelection()
        panel = .notes
        showPanel = true
    }

    func editNote(_ id: UUID, text: String) {
        var updated = marks
        guard let idx = updated.firstIndex(where: { $0.id == id }) else { return }
        let previous = updated[idx]
        guard previous.note != text else { return }
        updated[idx].note = text
        _ = applyMarkEdit(updated, undo: .replace(previous), failureTitle: "无法保存笔记")
    }

    func changeMarkColor(_ id: UUID, to color: MarkColor) {
        var updated = marks
        guard let idx = updated.firstIndex(where: { $0.id == id }) else { return }
        let previous = updated[idx]
        guard previous.resolvedColor != color else { return }
        updated[idx].color = color
        _ = applyMarkEdit(updated, undo: .replace(previous), failureTitle: "无法更改批注颜色")
    }

    func removeMark(_ id: UUID) {
        var updated = marks
        guard let idx = updated.firstIndex(where: { $0.id == id }) else { return }
        let previous = updated.remove(at: idx)
        _ = applyMarkEdit(updated, undo: .restore(previous, index: idx), failureTitle: "无法删除批注")
    }

    func undoAnnotation() {
        guard let action = annotationUndo.last else { return }
        if applyMarkEdit(action.applied(to: marks), failureTitle: "无法撤销批注") {
            annotationUndo.removeLast()
        }
    }

    func goToMark(_ mark: PaperMark) {
        guard let placement = mark.placements.first, let page = current?.document.page(at: placement.page) else { return }
        pdfView?.go(to: placement.bounds, on: page)
    }

    func showError(_ error: Error, title: String = "操作未完成") {
        notice = ReaderNotice(title: title, message: error.localizedDescription)
    }

    private func addMark(_ mark: PaperMark) -> Bool {
        applyMarkEdit(marks + [mark], undo: .remove(mark.id), failureTitle: "无法保存批注")
    }

    private func applyMarkEdit(_ updated: [PaperMark], undo: PaperAnnotationUndo? = nil, failureTitle: String) -> Bool {
        guard let paper = current else { return false }
        let previous = marks
        do {
            try persistMarks(updated)
            let previousByID = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let updatedByID = Dictionary(updated.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for mark in previous where updatedByID[mark.id] != mark {
                annotationObjects.removeValue(forKey: mark.id)?.forEach { $0.0.removeAnnotation($0.1) }
            }
            for mark in updated where previousByID[mark.id] != mark {
                draw(mark, on: paper.document)
            }
            pdfView?.needsDisplay = true
            if let undo {
                annotationUndo.append(undo)
                if annotationUndo.count > 40 { annotationUndo.removeFirst() }
            }
            return true
        } catch {
            showError(error, title: failureTitle)
            return false
        }
    }

    private func draw(_ mark: PaperMark, on document: PDFDocument) {
        annotationObjects[mark.id] = PaperAnnotationGeometry.makeAnnotations(for: mark, in: document)
    }

    private func persistLibrary(_ entries: [PaperEntry]) throws {
        try store.saveEntries(entries)
        library = entries
    }

    private func migrateLegacyLocations() {
        let legacy = library.filter { $0.contentHash == nil }
        guard !legacy.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            for entry in legacy {
                guard case let .found(url, _, fileState) = entry.lookupLocation() else { continue }
                var updated = entry
                do {
                    let verified = try updated.rememberLocation(url)
                    if let fileState, verified != fileState { continue }
                }
                catch { continue }
                await self?.applyMigratedLocation(updated, replacing: entry)
            }
        }
    }

    private func applyMigratedLocation(_ entry: PaperEntry, replacing original: PaperEntry) {
        guard let index = library.firstIndex(of: original) else { return }
        do { try updateEntry(entry, at: index) }
        catch { showError(error, title: "无法保存 PDF 校验信息") }
    }

    private func updateEntry(_ entry: PaperEntry, at index: Int) throws {
        guard library[index] != entry else { return }
        var updated = library
        updated[index] = entry
        try persistLibrary(updated)
    }

    private func readLibraryPaper(_ entry: PaperEntry, refreshingID: UUID? = nil, automatic: Bool = false) throws -> OpenPaper? {
        switch entry.lookupLocation() {
        case .missing:
            if automatic { throw changedPDFError }
            missingPaper = MissingPaper(entry: entry, contentMismatch: false)
            return nil
        case .contentMismatch:
            if automatic { fileRefreshNotice = "此路径出现了另一份 PDF，仍显示原文件。" }
            else { missingPaper = MissingPaper(entry: entry, contentMismatch: true) }
            return nil
        case let .found(url, refreshed, fileState):
            let (document, _) = try readPDFSnapshot(url, requiresEndMarker: automatic)
            let version = try FileVersion(url: url)
            try verifyPDFState(fileState, at: url)
            var updated = refreshed ?? entry
            var openedState = fileState
            if entry.contentHash == nil {
                let verified = try updated.rememberLocation(url)
                if let fileState, verified != fileState { throw changedPDFError }
                openedState = verified
            }
            if updated != entry, let index = library.firstIndex(where: { $0.id == entry.id }) {
                do { try updateEntry(updated, at: index) }
                catch { showError(error, title: "无法保存 PDF 的新位置") }
            }
            missingPaper = nil
            return OpenPaper(id: refreshingID ?? UUID(), url: url, title: entry.title, entryID: entry.id, version: version,
                             document: document, fileState: openedState, contentHash: updated.contentHash)
        }
    }

    private func watchOpenPaper(_ paper: OpenPaper) {
        fileRefreshTask?.cancel()
        paperFileWatcher = PaperFileWatcher(url: paper.url) { [weak self] in self?.scheduleFileRefresh() }
        scheduleFileRefresh()
    }

    private func scheduleFileRefresh() {
        guard !editingAnnotation, let paper = current else { return }
        if PaperFileState(at: paper.url) == paper.fileState {
            if fileRefreshNotice != nil { fileRefreshNotice = nil }
            return
        }
        fileRefreshTask?.cancel()
        fileRefreshTask = Task { [weak self] in
            for attempt in 0..<4 {
                do { try await Task.sleep(for: attempt == 0 ? .milliseconds(400) : .milliseconds(650)) }
                catch { return }
                guard let self, self.current?.document === paper.document else { return }
                if self.refreshOpenPaper(automatic: true) { return }
            }
        }
    }

    @discardableResult
    private func refreshOpenPaper(automatic: Bool) -> Bool {
        guard !(automatic && editingAnnotation), let previous = current else { return true }
        let observed = PaperFileState(at: previous.url)
        if automatic && observed == previous.fileState {
            fileRefreshNotice = nil
            return true
        }
        do {
            let next: OpenPaper
            if let id = previous.entryID, let entry = library.first(where: { $0.id == id }) {
                guard let restored = try readLibraryPaper(entry, refreshingID: previous.id, automatic: automatic) else { return true }
                next = restored
            } else {
                guard let observed else {
                    fileRefreshNotice = "PDF 暂不可读，仍显示上一次成功打开的版本。"
                    return !automatic
                }
                let (document, hash) = try readPDFSnapshot(previous.url, includingHash: true, requiresEndMarker: automatic)
                let version = try FileVersion(url: previous.url)
                try verifyPDFState(observed, at: previous.url)
                guard previous.followsPath || previous.fileState?.isSameFile(as: observed) == true || hash == previous.contentHash else {
                    fileRefreshNotice = "此路径出现了另一份 PDF，仍显示原文件。"
                    return true
                }
                next = OpenPaper(id: previous.id, url: previous.url, title: previous.title, entryID: nil, version: version,
                                 document: document, fileState: observed, contentHash: hash, followsPath: previous.followsPath)
            }
            if let hash = previous.contentHash, hash == next.contentHash {
                let relocated = OpenPaper(id: previous.id, url: next.url, title: next.title, entryID: next.entryID,
                                          version: next.version, document: previous.document, fileState: next.fileState,
                                          contentHash: hash, followsPath: next.followsPath)
                current = relocated
                fileRefreshNotice = nil
                watchOpenPaper(relocated)
                return true
            }
            if let hash = previous.contentHash, !marks.isEmpty {
                if let id = previous.entryID {
                    try? store.saveMarks(marks, for: id, version: previous.version, contentHash: hash)
                } else {
                    temporaryRevisionMarks[hash] = marks
                }
            }
            open(next, preserveViewport: true)
            return true
        } catch {
            if automatic { fileRefreshNotice = "PDF 正在更改或暂不可读，仍显示上一次成功打开的版本。" }
            else { showError(error, title: "无法重新载入 PDF") }
            return false
        }
    }

    private var changedPDFError: ReaderError {
        .message("PDF 在打开期间发生了更改，请重试。")
    }

    private func verifyPDFState(_ expected: PaperFileState?, at url: URL) throws {
        if let expected, PaperFileState(at: url) != expected { throw changedPDFError }
    }

    private func updateCategory(_ label: String, id: UUID) throws {
        var updated = library
        guard let index = updated.firstIndex(where: { $0.id == id }) else { return }
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        updated[index].category = name.isEmpty ? "未分类" : String(name.prefix(40))
        try persistLibrary(updated)
    }

    private func persistMarks(_ updated: [PaperMark]) throws {
        if let paper = current, let id = paper.entryID {
            try store.saveMarks(updated, for: id, version: paper.version, contentHash: paper.contentHash)
        }
        marks = updated
    }

    private func open(_ paper: OpenPaper, preserveViewport: Bool = false) {
        let previousMarks = preserveViewport && current?.contentHash == paper.contentHash ? marks : nil
        let viewport: ReadingPosition?
        if preserveViewport, let view = pdfView, let scroll = view.documentView?.enclosingScrollView {
            viewport = ReadingPosition(from: view, scrollView: scroll)
        } else {
            viewport = nil
        }
        if !preserveViewport { temporaryRevisionMarks.removeAll() }
        let position = readingPositions.open(entryID: paper.entryID, document: paper.document, preserving: viewport)
        readerTranslation.resetSelection()
        hasPDFSelection = false
        if preserveViewport { explanation.setQuote(nil) }
        else { explanation.open(documentID: paper.id, entryID: paper.entryID) }
        searchMatches = []
        searchStatus = ""
        pageNumber = position.map { max(0, min($0.pageIndex, paper.document.pageCount - 1)) + 1 } ?? 1
        annotationObjects = [:]
        annotationUndo = []
        marks = []
        fileRefreshNotice = nil
        current = paper
        readerTranslation.vocabulary.open(paper.document, scope: paper.contentHash.map(VocabularyScope.pdf))
        if let previousMarks {
            marks = previousMarks
        } else if let id = paper.entryID {
            do {
                let allowsLegacy = library.first { $0.id == id }?.usesLegacyMarks == true
                marks = try store.marks(for: id, version: paper.version, contentHash: paper.contentHash, allowsLegacy: allowsLegacy)
            } catch {
                showError(error, title: "无法读取已保存批注")
            }
        } else if let hash = paper.contentHash {
            marks = temporaryRevisionMarks[hash] ?? []
        }
        marks.forEach { draw($0, on: paper.document) }
        watchOpenPaper(paper)
    }

    private func showSearchMatch() {
        let match = searchMatches[searchIndex]
        pdfView?.setCurrentSelection(match, animate: true)
        pdfView?.go(to: match)
        searchStatus = "\(searchIndex + 1) / \(searchMatches.count)"
    }

    private func readPDF(_ url: URL) throws -> PDFDocument {
        try readPDFSnapshot(url).0
    }

    private func readPDFSnapshot(_ url: URL, includingHash: Bool = false,
                                 requiresEndMarker: Bool = false) throws -> (PDFDocument, Data?) {
        // Keep this version's bytes independent of the file while an editor writes the next one.
        let data = try Data(contentsOf: url)
        if requiresEndMarker && data.suffix(65_536).range(of: Data("%%EOF".utf8)) == nil {
            throw changedPDFError
        }
        guard let document = PDFDocument(data: data), document.pageCount > 0 || document.isLocked else {
            throw ReaderError.message("文件不可读、已被移动，或不是有效的 PDF。")
        }
        guard !document.isLocked else { throw ReaderError.message("此 PDF 有密码。请先解锁并保存一份副本。") }
        return (document, includingHash ? Data(SHA256.hash(data: data)) : nil)
    }

    private func titleFor(_ document: PDFDocument, at url: URL) -> String {
        let title = (document.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let title, !title.isEmpty { return String(title.prefix(250)) }
        return url.deletingPathExtension().lastPathComponent
    }
}

@MainActor
fileprivate final class ReaderTranslationPreferences {
    @Published private(set) var value: ReaderPreferences
    private let credentials: PaperCredentials
    let store: PaperStore
    private var sessionKeys: [String: String] = [:]

    init(_ value: ReaderPreferences, store: PaperStore, credentials: PaperCredentials) {
        self.value = value
        self.store = store
        self.credentials = credentials
    }

    func save(_ preferences: ReaderPreferences) throws {
        try store.savePreferences(preferences)
        value = preferences
    }

    func requiredKey(_ config: APIConfiguration, allowingInteraction: Bool = false, explanation: Bool = false) throws -> String {
        _ = try config.checkedModel()
        return try keyForEndpoint(config, allowingInteraction: allowingInteraction, explanation: explanation)
    }

    func keyForEndpoint(_ config: APIConfiguration, allowingInteraction: Bool, explanation: Bool = false) throws -> String {
        let account = keychainAccount(try config.credentialAccount(), explanation: explanation)
        if let key = sessionKeys[account] { return key }
        guard let key = try credentials.key(for: account, allowingInteraction: allowingInteraction), !key.isEmpty else {
            throw ReaderError.message("请先填写 API 密钥。")
        }
        sessionKeys[account] = key
        return key
    }

    func modelListingKey(_ config: APIConfiguration, draft: String, explanation: Bool = false) throws -> String {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = try typed.isEmpty ? keyForEndpoint(config, allowingInteraction: true, explanation: explanation) : typed
        guard key.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw ReaderError.message("API 密钥应为一行。")
        }
        return key
    }

    func hasKey(for endpoint: String, explanation: Bool = false) -> Bool {
        let account = keychainAccount(endpoint, explanation: explanation)
        return sessionKeys[account] != nil || (try? credentials.hasKey(for: account)) == true
    }

    func saveKey(_ key: String, for endpoint: String, explanation: Bool = false) throws {
        let account = keychainAccount(endpoint, explanation: explanation)
        try credentials.set(key, for: account)
        sessionKeys[account] = key
    }

    private func keychainAccount(_ endpoint: String, explanation: Bool) -> String {
        explanation ? "explanation:\(endpoint)" : endpoint
    }
}

@MainActor
final class PDFSelectionTranslator: ObservableObject {
    let vocabulary: VocabularyDiscovery
    @Published private(set) var selectionText = ""
    @Published private(set) var sourceBlocks: [PDFSelectionLayout.Block] = []
    @Published private(set) var translationBlocks: [PDFSelectionLayout.Block] = []
    @Published private(set) var translating = false
    @Published private(set) var translationError: String?
    @Published private(set) var preferences: ReaderPreferences
    @Published private(set) var localConfiguration: TranslationSession.Configuration?
    @Published var settingsNotice: ReaderNotice?

    private let settings: ReaderTranslationPreferences
    private let api: PaperAPI
    private let sourceLanguage = Locale.Language(identifier: "en")
    private let targetLanguage = Locale.Language(identifier: "zh-Hans")
    private var selectionTask: Task<Void, Never>?
    private var pdfSelection: PDFSelection?
    private var localJob: SelectionJob?
    private var activeJobID: UUID?
    private var preferenceChanges: AnyCancellable?

    fileprivate init(settings: ReaderTranslationPreferences, api: PaperAPI) {
        self.settings = settings
        self.api = api
        preferences = settings.value
        vocabulary = VocabularyDiscovery(api: api, directory: settings.store.directory) {
            let config = settings.value.api
            return (config, try settings.requiredKey(config))
        }
        preferenceChanges = settings.$value.dropFirst().sink { [weak self] updated in
            guard let self else { return }
            let engineChanged = self.preferences.mode != updated.mode || self.preferences.api != updated.api
            self.preferences = updated
            if engineChanged {
                self.cancelTranslation()
                self.translationError = nil
            }
        }
    }

    deinit { selectionTask?.cancel() }

    var translation: String {
        translationBlocks.map { block in
            switch block {
            case .prose(let text): text
            case .formula(let formula): formula.text
            }
        }.joined(separator: "\n\n")
    }

    var isAPIConfigured: Bool {
        guard let account = try? preferences.api.credentialAccount(),
              (try? preferences.api.checkedModel()) != nil else { return false }
        return settings.hasKey(for: account)
    }

    @discardableResult
    func changeSelection(_ selection: PDFSelection?) -> Bool {
        // PDFKit clears its live selection on a plain click. Keep the translation
        // snapshot (and any in-flight job) until another passage is selected.
        guard let selection, let raw = selection.string else { return false }
        let text = normalizeSelection(raw)
        guard !text.isEmpty else { return false }
        if text == selectionText, let pdfSelection {
            let pages = selection.pages
            if pages == pdfSelection.pages,
               pages.allSatisfy({ selection.bounds(for: $0) == pdfSelection.bounds(for: $0) }) { return false }
        }
        updateSelection(text, pdfSelection: selection.copy() as? PDFSelection)
        return true
    }

    @discardableResult
    func setSelectedText(_ source: String) -> Bool {
        let text = normalizeSelection(source)
        guard !text.isEmpty, selectionText != text || pdfSelection != nil else { return false }
        updateSelection(text, pdfSelection: nil)
        return true
    }

    // Preserve finished results across tab switches without starting work in
    // a hidden pane. A new document always calls resetSelection directly.
    func leaveTranslationPane() {
        if translationBlocks.isEmpty { resetSelection() }
    }

    func resetSelection() {
        cancelTranslation()
        pdfSelection = nil
        localConfiguration = nil
        selectionText = ""
        sourceBlocks = []
        translationBlocks = []
        translationError = nil
    }

    private func cancelTranslation() {
        selectionTask?.cancel()
        selectionTask = nil
        localJob = nil
        activeJobID = nil
        translating = false
    }

    private func updateSelection(_ text: String, pdfSelection: PDFSelection?) {
        selectionText = text
        self.pdfSelection = pdfSelection
        sourceBlocks = text.components(separatedBy: "\n\n").filter { !$0.isEmpty }.map { .prose($0) }
        scheduleTranslation(debounce: true)
    }

    func setMode(_ mode: TranslationMode) {
        guard mode != preferences.mode else { return }
        var changed = preferences
        changed.mode = mode
        do {
            try settings.save(changed)
            scheduleTranslation(debounce: false)
        } catch {
            settingsNotice = ReaderNotice(title: "无法保存翻译设置", message: error.localizedDescription)
        }
    }

    func retranslate() { scheduleTranslation(debounce: false) }

    // A writing request is explicit and independent of the PDF selection and its translation mode.
    func translateForWriting(_ chinese: String) async throws -> String {
        try Task.checkCancellation()
        let text = chinese.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ReaderError.message("请输入要翻译的中文。") }
        guard text.count <= 14_000 else { throw ReaderError.message("中文内容过长，请分段翻译。") }
        let config = preferences.api
        let key = try settings.requiredKey(config)
        let english = try await api.translateForWriting(text, config: config, key: key)
        try Task.checkCancellation()
        return english
    }

    func runLocal(_ session: TranslationSession) async {
        guard let job = localJob, activeJobID == job.id else { return }
        localJob = nil
        await translateLocally(job, using: session)
    }

    private func translateLocally(_ job: SelectionJob, using session: TranslationSession) async {
        do {
            let output = try await translateProse(in: job) { paragraphs in
                if paragraphs.count == 1 {
                    return [try await session.translate(paragraphs[0]).targetText]
                }
                let requests = paragraphs.map { TranslationSession.Request(sourceText: $0) }
                return try await session.translations(from: requests).map(\.targetText)
            }
            finish(job.id, result: .success(output))
        } catch is CancellationError {
            finish(job.id, result: .failure(ReaderError.message("本机翻译已暂停。语言包就绪后，可以重新翻译选区。")))
        } catch {
            let reason = error.localizedDescription
            finish(job.id, result: .failure(ReaderError.message("本机翻译未完成。请确认 macOS 已下载英语和简体中文语言包。\n" + reason)))
        }
    }

    private func scheduleTranslation(debounce: Bool) {
        cancelTranslation()
        translationBlocks = []
        translationError = nil
        translating = !selectionText.isEmpty
        guard !selectionText.isEmpty else { return }
        let id = UUID()
        let selection = pdfSelection
        let fallbackBlocks = sourceBlocks
        let sourceLength = selectionText.count
        activeJobID = id
        selectionTask = Task {
            do {
                if debounce { try await Task.sleep(for: .milliseconds(360)) }
                try Task.checkCancellation()
                let blocks = selection.map { PDFSelectionLayout(selection: $0).blocks } ?? fallbackBlocks
                sourceBlocks = blocks
                let job = SelectionJob(id: id, blocks: blocks)
                guard blocks.contains(where: { if case .prose = $0 { return true }; return false }) else {
                    finish(id, result: .success(blocks))
                    return
                }
                if preferences.mode == .local {
                    try await startLocal(job)
                } else {
                    guard sourceLength <= 14_000 else { throw ReaderError.message("选区较长，请分段翻译。") }
                    let config = preferences.api
                    let key = try settings.requiredKey(config)
                    let output = try await translateProse(in: job) {
                        try await api.translateParagraphs($0, config: config, key: key)
                    }
                    finish(id, result: .success(output))
                }
            } catch is CancellationError {
                return
            } catch {
                finish(id, result: .failure(error))
            }
        }
    }

    private func translateProse(
        in job: SelectionJob,
        using engine: ([String]) async throws -> [String]
    ) async throws -> [PDFSelectionLayout.Block] {
        let prose = job.blocks.compactMap { block -> ProtectedProse? in
            guard case .prose(let text) = block else { return nil }
            return ProtectedProse(text)
        }
        let translated = try await engine(prose.map(\.text))
        try Task.checkCancellation()
        guard activeJobID == job.id else { throw CancellationError() }
        guard translated.count == prose.count else {
            throw ReaderError.message("翻译返回的段落数量不符，请重新翻译选区。")
        }

        var restored = zip(prose, translated).map { $0.restoringMath(in: $1) }
        let unresolved = restored.indices.filter { restored[$0] == nil }
        if !unresolved.isEmpty {
            let fragments = unresolved.map { prose[$0].fallbackFragments }
            let requests = fragments.flatMap { $0 }
            let translatedFragments = requests.isEmpty ? [] : try await engine(requests)
            try Task.checkCancellation()
            guard activeJobID == job.id else { throw CancellationError() }
            guard translatedFragments.count == requests.count else {
                throw ReaderError.message("翻译返回的段落数量不符，请重新翻译选区。")
            }
            var offset = 0
            for (index, fragment) in zip(unresolved, fragments) {
                let end = offset + fragment.count
                restored[index] = prose[index].stitching(Array(translatedFragments[offset..<end]))
                offset = end
            }
        }

        var paragraphs = zip(restored, translated).map { $0 ?? $1 }.makeIterator()
        return job.blocks.map { block in
            guard case .prose = block, let paragraph = paragraphs.next() else { return block }
            return .prose(paragraph)
        }
    }

    private func startLocal(_ job: SelectionJob) async throws {
        if #available(macOS 26, *),
           await LanguageAvailability().status(from: sourceLanguage, to: targetLanguage) == .installed {
            try Task.checkCancellation()
            let session = TranslationSession(installedSource: sourceLanguage, target: targetLanguage)
            await translateLocally(job, using: session)
            return
        }
        try Task.checkCancellation()
        localJob = job
        if var configuration = localConfiguration {
            configuration.invalidate()
            localConfiguration = configuration
        } else {
            localConfiguration = .init(source: sourceLanguage, target: targetLanguage)
        }
    }

    private func finish(_ id: UUID, result: Result<[PDFSelectionLayout.Block], Error>) {
        guard activeJobID == id else { return }
        translating = false
        switch result {
        case .success(let blocks): translationBlocks = blocks
        case .failure(let error): translationError = error.localizedDescription
        }
    }

    func saveAPI(_ config: APIConfiguration, key: String) throws {
        _ = try config.checkedModel()
        let account = try config.credentialAccount()
        let replacement = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !replacement.isEmpty {
            guard replacement.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw ReaderError.message("API 密钥应为一行。")
            }
            try settings.saveKey(replacement, for: account)
        } else {
            _ = try settings.requiredKey(config, allowingInteraction: true)
        }
        var updated = preferences
        updated.api = config
        try settings.save(updated)
        if preferences.mode == .api {
            retranslate()
        }
    }

    func authorizeSavedAPIKey(_ config: APIConfiguration) throws {
        let account = try config.credentialAccount()
        _ = try settings.keyForEndpoint(config, allowingInteraction: true)
        if preferences.mode == .api, (try? preferences.api.credentialAccount()) == account {
            retranslate()
        }
    }

    func availableAPIModels(_ config: APIConfiguration, key: String) async throws -> [String] {
        let secret = try settings.modelListingKey(config, draft: key)
        return try await api.availableModels(config: config, key: secret)
    }

    func testAPI(_ config: APIConfiguration, key: String) async throws -> String {
        let typed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveKey = try typed.isEmpty ? settings.requiredKey(config, allowingInteraction: true) : typed
        guard effectiveKey.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw ReaderError.message("API 密钥应为一行。")
        }
        return try await api.translate("Select a sentence to translate it.", config: config, key: effectiveKey)
    }
}

private extension PDFDocument {
    func stringAtPage(_ index: Int) -> String? { page(at: index)?.string }
}
