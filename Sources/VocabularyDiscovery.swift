import Combine
import PDFKit

/// One transient set of suggestions per PDF pane. Only an explicit button press starts a request.
@MainActor
final class VocabularyDiscovery: ObservableObject {
    @Published private(set) var terms: [VocabularyTerm] = []
    @Published private(set) var busy = false
    @Published private(set) var hasSelection = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var resultID: UUID?
    private(set) var singleLookup = false

    private weak var document: PDFDocument?
    private weak var view: PDFView?
    private var request: Task<Void, Never>?
    private let api: PaperAPI
    private let credential: @MainActor () throws -> (APIConfiguration, String)

    init(api: PaperAPI, credential: @escaping @MainActor () throws -> (APIConfiguration, String)) {
        self.api = api
        self.credential = credential
    }

    deinit { request?.cancel() }

    func open(_ newDocument: PDFDocument?) {
        guard document !== newDocument || newDocument == nil else { return }
        cancel()
        document = newDocument
        terms = []
        singleLookup = false
        resultID = nil
        errorMessage = nil
        hasSelection = false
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
        guard !busy, let document else { return }
        errorMessage = nil
        let config: APIConfiguration
        let key: String
        let selected: [Int: String]?
        do {
            selected = selectionOnly ? try selectedPages(in: document) : nil
            (config, key) = try credential()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        busy = true
        request = Task { [weak self, api] in
            do {
                try Task.checkCancellation()
                let pages: [Int: String]
                if let selected { pages = selected }
                else { pages = try await VocabularyExtraction.sample(document) }
                try Task.checkCancellation()
                let words = try await VocabularyExtraction.identify(
                    pages: pages, configuration: config, key: key, api: api, selection: selectionOnly
                )
                try Task.checkCancellation()
                guard let self, self.document === document else { return }
                if words.isEmpty {
                    errorMessage = "没有提取到合适的词汇。可以选中一个词或一小段英文再试。"
                } else {
                    // Keep unprocessed suggestions accessible after looking up a particular phrase.
                    singleLookup = selectionOnly && words.count == 1
                    let keys = Set(words.map { VocabularyBook.key($0.term) })
                    terms = words + terms.filter { !keys.contains(VocabularyBook.key($0.term)) }
                    resultID = UUID()
                }
            } catch {
                guard !Task.isCancelled, self?.document === document else { return }
                self?.errorMessage = error.localizedDescription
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
