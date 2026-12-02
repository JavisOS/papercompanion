import AppKit
import Combine
import PDFKit
import SwiftUI
import Translation
import UniformTypeIdentifiers

enum ReaderPanel: String, CaseIterable, Identifiable {
    case translation = "翻译"
    case notes = "批注"
    var id: Self { self }
}

struct OpenPaper {
    let id = UUID()
    let url: URL
    let title: String
    let entryID: UUID?
    let version: FileVersion
    let document: PDFDocument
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
    @Published private(set) var classifying: Set<UUID> = []
    @Published private(set) var pageNumber = 0
    @Published private(set) var zoomPercent = 100
    @Published private(set) var searchStatus = ""
    @Published var panel = ReaderPanel.translation
    @Published var showPanel = true
    @Published var pendingImport: PendingImport?
    @Published var missingPaper: MissingPaper?
    @Published var pendingRelink: PendingPaperRelink?
    @Published var notice: ReaderNotice?

    let store: PaperStore
    let readerTranslation: PDFSelectionTranslator
    let writingTranslation: PDFSelectionTranslator
    private let translationSettings: ReaderTranslationPreferences
    private let api: PaperAPI
    private var translationChanges: AnyCancellable?
    private let readingPositions: ReadingPositionTracker
    private weak var pdfView: PDFView?
    private var annotationObjects: [UUID: [(PDFPage, PDFAnnotation)]] = [:]
    private var searchMatches: [PDFSelection] = []
    private var searchIndex = 0

    init(store: PaperStore = .appStore(), credentials: PaperCredentials = KeychainCredentials(), api: PaperAPI = PaperAPI()) {
        self.store = store
        self.api = api
        let loaded = Result { try store.preferences() }
        let settings = ReaderTranslationPreferences((try? loaded.get()) ?? ReaderPreferences(),
                                                    store: store, credentials: credentials)
        translationSettings = settings
        readerTranslation = PDFSelectionTranslator(settings: settings, api: api)
        writingTranslation = PDFSelectionTranslator(settings: settings, api: api)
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

    func importPaper(_ url: URL, choice: ImportChoice) {
        pendingImport = nil
        do {
            let url = url.resolvingSymlinksInPath()
            let initialState = choice == .temporary ? nil : PaperFileState(at: url)
            let document = try readPDF(url)
            let version = try FileVersion(url: url)
            let title = titleFor(document, at: url)
            if choice == .temporary {
                open(OpenPaper(url: url, title: title, entryID: nil, version: version, document: document))
                return
            }

            var imported = PaperEntry(title: title, path: url.path)
            let importedState = try imported.rememberLocation(url)
            guard initialState == importedState else { throw changedPDFError }
            try verifyPDFState(importedState, at: url)
            var saved = library
            let matches = saved.firstIndex { candidate in
                if candidate.contentHash == imported.contentHash {
                    return candidate.path == imported.path || candidate.matchesFileIdentity(of: imported)
                }
                guard candidate.contentHash == nil,
                      case let .found(location, _, _) = candidate.lookupLocation() else { return false }
                return location == url
            }
            var entry: PaperEntry
            if let index = matches {
                entry = saved[index]
                entry.useVerifiedLocation(of: imported)
                saved[index] = entry
            } else {
                entry = imported
                saved.append(entry)
            }
            if saved != library { try persistLibrary(saved) }
            open(OpenPaper(url: url, title: entry.title, entryID: entry.id, version: version, document: document))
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
                           version: version, document: document))
        } catch {
            showError(error, title: "无法关联 PDF")
        }
    }

    func removeEntry(_ id: UUID) {
        do {
            try persistLibrary(library.filter { $0.id != id })
            if let paper = current, paper.entryID == id {
                _ = readingPositions.open(entryID: nil, document: paper.document)
                current = OpenPaper(url: paper.url, title: paper.title, entryID: nil,
                                    version: paper.version, document: paper.document)
            }
            try store.removeReadingPosition(for: id)
            try store.removeMarks(for: id)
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
        guard let current else { return }
        if let id = current.entryID, let entry = library.first(where: { $0.id == id }) {
            openEntry(entry)
        } else {
            importPaper(current.url, choice: .temporary)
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
        if readerTranslation.changeSelection(view.currentSelection), !selectionText.isEmpty { panel = .translation }
    }

    func setSelectedText(_ source: String) {
        if readerTranslation.setSelectedText(source), !selectionText.isEmpty { panel = .translation }
    }

    func setMode(_ mode: TranslationMode) { readerTranslation.setMode(mode) }

    func saveAPI(_ config: APIConfiguration, key: String) throws {
        try readerTranslation.saveAPI(config, key: key)
    }

    func markSelection(as kind: MarkKind) {
        guard let paper = current, let selection = pdfView?.currentSelection, !selectionText.isEmpty else {
            showError(ReaderError.message("请先在 PDF 上选中文字。"))
            return
        }
        let lines = selection.selectionsByLine()
        let placements = lines.flatMap { line in
            line.pages.compactMap { page -> MarkPlacement? in
                let bounds = line.bounds(for: page)
                guard !bounds.isEmpty, !bounds.isInfinite else { return nil }
                return MarkPlacement(page: paper.document.index(for: page), bounds: bounds)
            }
        }
        guard !placements.isEmpty else { showError(ReaderError.message("无法标记当前选区。")); return }
        addMark(PaperMark(kind: kind, placements: placements, excerpt: String(selectionText.prefix(260)), note: ""))
        pdfView?.clearSelection()
    }

    func addNote(_ text: String) {
        guard let paper = current, let page = pdfView?.currentSelection?.pages.first ?? pdfView?.currentPage else { return }
        let region: CGRect
        if let selection = pdfView?.currentSelection, !selectionText.isEmpty {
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
        addMark(PaperMark(kind: .note, placements: [placement], excerpt: String(selectionText.prefix(260)), note: text))
        pdfView?.clearSelection()
        panel = .notes
        showPanel = true
    }

    func editNote(_ id: UUID, text: String) {
        var updated = marks
        guard let idx = updated.firstIndex(where: { $0.id == id }) else { return }
        updated[idx].note = text
        do {
            try persistMarks(updated)
            annotationObjects[id]?.forEach { $0.1.contents = text }
            pdfView?.needsDisplay = true
        } catch {
            showError(error, title: "无法保存笔记")
        }
    }

    func removeMark(_ id: UUID) {
        do {
            try persistMarks(marks.filter { $0.id != id })
            annotationObjects.removeValue(forKey: id)?.forEach { $0.0.removeAnnotation($0.1) }
            pdfView?.needsDisplay = true
        } catch {
            showError(error, title: "无法移除批注")
        }
    }

    func goToMark(_ mark: PaperMark) {
        guard let placement = mark.placements.first, let page = current?.document.page(at: placement.page) else { return }
        pdfView?.go(to: placement.bounds, on: page)
    }

    func showError(_ error: Error, title: String = "操作未完成") {
        notice = ReaderNotice(title: title, message: error.localizedDescription)
    }

    private func addMark(_ mark: PaperMark) {
        guard let paper = current else { return }
        do {
            try persistMarks(marks + [mark])
            draw(mark, on: paper.document)
            pdfView?.needsDisplay = true
        } catch {
            showError(error, title: "无法保存批注")
        }
    }

    private func draw(_ mark: PaperMark, on document: PDFDocument) {
        annotationObjects[mark.id] = mark.placements.compactMap { placement in
            guard placement.page >= 0, placement.page < document.pageCount,
                  let page = document.page(at: placement.page), !placement.bounds.isEmpty else { return nil }
            let type: PDFAnnotationSubtype
            switch mark.kind {
            case .highlight: type = .highlight
            case .underline: type = .underline
            case .note: type = .text
            }
            let annotation = PDFAnnotation(bounds: placement.bounds, forType: type, withProperties: nil)
            annotation.userName = "纸间"
            switch mark.kind {
            case .highlight: annotation.color = NSColor.systemYellow.withAlphaComponent(0.5)
            case .underline: annotation.color = NSColor.systemBlue
            case .note:
                annotation.color = NSColor.systemOrange
                annotation.iconType = .note
                annotation.contents = mark.note
            }
            page.addAnnotation(annotation)
            return (page, annotation)
        }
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

    private func readLibraryPaper(_ entry: PaperEntry) throws -> OpenPaper? {
        switch entry.lookupLocation() {
        case .missing:
            missingPaper = MissingPaper(entry: entry, contentMismatch: false)
            return nil
        case .contentMismatch:
            missingPaper = MissingPaper(entry: entry, contentMismatch: true)
            return nil
        case let .found(url, refreshed, fileState):
            let document = try readPDF(url)
            let version = try FileVersion(url: url)
            try verifyPDFState(fileState, at: url)
            var updated = refreshed ?? entry
            if entry.contentHash == nil {
                let verified = try updated.rememberLocation(url)
                if let fileState, verified != fileState { throw changedPDFError }
            }
            if updated != entry, let index = library.firstIndex(where: { $0.id == entry.id }) {
                do { try updateEntry(updated, at: index) }
                catch { showError(error, title: "无法保存 PDF 的新位置") }
            }
            missingPaper = nil
            return OpenPaper(url: url, title: entry.title, entryID: entry.id, version: version, document: document)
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
            try store.saveMarks(updated, for: id, version: paper.version)
        }
        marks = updated
    }

    private func open(_ paper: OpenPaper) {
        let position = readingPositions.open(entryID: paper.entryID, document: paper.document)
        readerTranslation.resetSelection()
        searchMatches = []
        searchStatus = ""
        pageNumber = position.map { max(0, min($0.pageIndex, paper.document.pageCount - 1)) + 1 } ?? 1
        annotationObjects = [:]
        marks = []
        current = paper
        if let id = paper.entryID {
            do {
                marks = try store.marks(for: id, version: paper.version)
                marks.forEach { draw($0, on: paper.document) }
            } catch {
                showError(error, title: "无法读取已保存批注")
            }
        }
    }

    private func showSearchMatch() {
        let match = searchMatches[searchIndex]
        pdfView?.setCurrentSelection(match, animate: true)
        pdfView?.go(to: match)
        searchStatus = "\(searchIndex + 1) / \(searchMatches.count)"
    }

    private func readPDF(_ url: URL) throws -> PDFDocument {
        guard let document = PDFDocument(url: url), document.pageCount > 0 || document.isLocked else {
            throw ReaderError.message("文件不可读、已被移动，或不是有效的 PDF。")
        }
        guard !document.isLocked else { throw ReaderError.message("此 PDF 有密码。请先解锁并保存一份副本。") }
        return document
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
    let credentials: PaperCredentials
    private let store: PaperStore

    init(_ value: ReaderPreferences, store: PaperStore, credentials: PaperCredentials) {
        self.value = value
        self.store = store
        self.credentials = credentials
    }

    func save(_ preferences: ReaderPreferences) throws {
        try store.savePreferences(preferences)
        value = preferences
    }

    func requiredKey(_ config: APIConfiguration, allowingInteraction: Bool = false) throws -> String {
        _ = try config.checkedModel()
        guard let key = try credentials.key(for: config.credentialAccount(), allowingInteraction: allowingInteraction),
              !key.isEmpty else {
            throw ReaderError.message("请先配置 API 地址、模型和密钥。")
        }
        return key
    }
}

@MainActor
final class PDFSelectionTranslator: ObservableObject {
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
        preferenceChanges = settings.$value.dropFirst().sink { [weak self] updated in
            guard let self else { return }
            let engineChanged = self.preferences.mode != updated.mode || updated.mode == .api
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
        return (try? settings.credentials.hasKey(for: account)) == true
    }

    @discardableResult
    func changeSelection(_ selection: PDFSelection?) -> Bool {
        let text = normalizeSelection(selection?.string ?? "")
        if text == selectionText {
            if let selection, let pdfSelection {
                let pages = selection.pages
                if pages == pdfSelection.pages,
                   pages.allSatisfy({ selection.bounds(for: $0) == pdfSelection.bounds(for: $0) }) { return false }
            } else if text.isEmpty {
                return false
            }
        }
        updateSelection(text, pdfSelection: selection?.copy() as? PDFSelection)
        return true
    }

    @discardableResult
    func setSelectedText(_ source: String) -> Bool {
        let text = normalizeSelection(source)
        guard selectionText != text || pdfSelection != nil else { return false }
        updateSelection(text, pdfSelection: nil)
        return true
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

    private func scheduleTranslation(debounce: Bool, authorizedCredential: (account: String, key: String)? = nil) {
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
                let extracted = selection.map { PDFSelectionLayout(selection: $0).blocks } ?? []
                let blocks = extracted.isEmpty ? fallbackBlocks : extracted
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
                    let key: String
                    if let authorizedCredential, try config.credentialAccount() == authorizedCredential.account {
                        key = authorizedCredential.key
                    } else {
                        key = try settings.requiredKey(config)
                    }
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
        let authorizedKey: String
        if !replacement.isEmpty {
            guard replacement.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw ReaderError.message("API 密钥应为一行。")
            }
            try settings.credentials.set(replacement, for: account)
            authorizedKey = replacement
        } else {
            authorizedKey = try settings.requiredKey(config, allowingInteraction: true)
        }
        var updated = preferences
        updated.api = config
        try settings.save(updated)
        if preferences.mode == .api {
            scheduleTranslation(debounce: false, authorizedCredential: (account, authorizedKey))
        }
    }

    func authorizeSavedAPIKey(_ config: APIConfiguration) throws {
        let account = try config.credentialAccount()
        let key = try settings.requiredKey(config, allowingInteraction: true)
        if preferences.mode == .api, (try? preferences.api.credentialAccount()) == account {
            scheduleTranslation(debounce: false, authorizedCredential: (account, key))
        }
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
