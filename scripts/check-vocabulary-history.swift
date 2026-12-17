import AppKit
import CoreText
import PDFKit

private final class HistoryFixture: URLProtocol {
    private static let lock = NSLock()
    private static var responses: [([String], (input: Int, output: Int)?)] = []
    private static var prompts: [String] = []
    private static var batches: [[Int: String]] = []
    static var requests: [String] { lock.withLock { prompts } }
    static var excerpts: [[Int: String]] { lock.withLock { batches } }

    static func respond(with words: [String], usage: (input: Int, output: Int)?) {
        lock.withLock { responses.append((words, usage)) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        precondition(url.host == "history.example.test")
        let body = try! JSONSerialization.jsonObject(with: requestBody()) as! [String: Any]
        let messages = body["messages"] as! [[String: String]]
        let pages = try! JSONDecoder().decode([Int: String].self, from: Data(messages.last!["content"]!.utf8))
        precondition((1...12).contains(pages.count) && pages.values.reduce(0) { $0 + $1.count } <= 12_000)
        let (words, usage) = Self.lock.withLock {
            precondition(!Self.responses.isEmpty, "Unexpected vocabulary request")
            Self.prompts.append(messages.first!["content"]!.lowercased())
            Self.batches.append(pages)
            return Self.responses.removeFirst()
        }
        let page = String(pages.keys.min()!)
        let items = words.map { ["term": $0, "meaning": "测试释义", "page": page] }
        let result = String(decoding: try! JSONSerialization.data(withJSONObject: items), as: UTF8.self)
        var payload: [String: Any] = ["choices": [["message": ["content": result]]]]
        if let usage {
            payload["usage"] = ["prompt_tokens": usage.input, "completion_tokens": usage.output]
        }
        let data = try! JSONSerialization.data(withJSONObject: payload)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func requestBody() -> Data {
        if let data = request.httpBody { return data }
        let stream = request.httpBodyStream!
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 4096)
        var bytes = Data()
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        return bytes
    }
}

@main
@MainActor
struct CheckVocabularyHistory {
    static func main() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HistoryFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let api = PaperAPI(session: session)
        let config = APIConfiguration(provider: .relayOpenAI, baseURL: "https://history.example.test", model: "fixture")
        var keyReads = 0
        func launch() -> VocabularyDiscovery {
            VocabularyDiscovery(api: api, directory: folder) {
                keyReads += 1
                return (config, "synthetic-history-credential")
            }
        }

        // Both documents mention the same words. Only the active paper's past choices may be sent.
        let sentences = (1...49).map { "In study \($0), we test robustness, replication, variability and reproducibility." }
        let pdfA = makePDF(sentences)
        let pdfB = makePDF(["We measure variability and robustness in a different replication study."])
        defer { withExtendedLifetime((pdfA, pdfB)) {} }
        let scopeA = VocabularyScope.pdf(Data(repeating: 1, count: 32))
        let scopeB = VocabularyScope.pdf(Data(repeating: 2, count: 32))
        let book = VocabularyBook(directory: folder)
        let first = launch()
        first.open(pdfB, scope: scopeB)
        try await scan(first, ["variability"])
        book.add(first.terms[0], source: "Separate paper", mastered: true)
        first.open(pdfA, scope: scopeA)
        precondition(first.rounds.isEmpty && first.terms.isEmpty)
        await first.prepareIndex()
        precondition(first.progress?.completed == 0 && first.progress?.total == 49)
        precondition(keyReads == 1 && HistoryFixture.requests.count == 1)
        try await scan(first, ["robustness"], usage: (175, 20))
        precondition(first.progress?.completed == 12 && first.rounds[0].sourceIDs?.count == 12)
        precondition(first.rounds[0].excludedTermCount == 0)
        precondition(first.latestNovel.map(\.term) == ["robustness"])
        precondition(!first.rounds[0].selection && !first.rounds[0].truncated)
        let originalID = first.rounds[0].id
        first.open(nil)

        let reopened = launch()
        reopened.open(pdfA, scope: scopeA)
        await reopened.prepareIndex()
        precondition(reopened.progress?.completed == 12 && reopened.progress?.total == 49)
        precondition(reopened.rounds.map(\.id) == [originalID])
        precondition(reopened.terms.map(\.term) == ["robustness"])
        precondition(reopened.rounds[0].usage?.inputTokens == 175 && reopened.rounds[0].usage?.outputTokens == 20)
        precondition(keyReads == 2 && HistoryFixture.requests.count == 2)
        try await scan(reopened, ["ROBUSTNESS", "replication"], usage: (189, 52))
        precondition(reopened.progress?.completed == 24)
        precondition(reopened.rounds[1].excludedTermCount == 1)
        let prompt = HistoryFixture.requests.last!
        precondition(prompt.contains("robustness") && !prompt.contains("variability"))
        precondition(!prompt.contains("测试释义") && !prompt.contains("separate paper"))
        precondition(reopened.rounds[1].words.count == 2 && reopened.terms.count == 2)
        precondition(reopened.latestNovel.map(\.term) == ["replication"])

        try await scan(reopened, ["replication"])
        precondition(reopened.latestNovel.isEmpty && reopened.terms.count == 2)
        precondition(reopened.progress?.completed == 36)
        try await scan(reopened, [], usage: (215, 2))
        precondition(reopened.latestNovel.isEmpty && reopened.rounds.last!.words.isEmpty)
        precondition(reopened.progress?.completed == 48 && reopened.progress?.isComplete == false)
        let resumed = launch()
        resumed.open(pdfA, scope: scopeA)
        await resumed.prepareIndex()
        precondition(resumed.progress?.completed == 48)
        precondition(resumed.rounds.map(\.id) == reopened.rounds.map(\.id))
        precondition(resumed.terms.count == 2)
        // Missing usage stays unknown, even between two metered rounds.
        precondition(resumed.rounds.map { $0.usage?.totalTokens } == [195, 241, nil, 217])
        precondition(resumed.rounds.map(\.excludedTermCount) == [0, 1, 2, 2])
        try await scan(resumed, ["reproducibility"])
        precondition(resumed.latestNovel.map(\.term) == ["reproducibility"])
        precondition(resumed.terms.count == 3)
        precondition(resumed.progress?.completed == 49 && resumed.progress?.isComplete == true)
        let ids = resumed.rounds.flatMap { $0.sourceIDs ?? [] }
        precondition(ids.count == 49 && Set(ids).count == 49)
        let sent = HistoryFixture.excerpts.dropFirst().flatMap { $0.keys.sorted() }
        precondition(sent == Array(1...49))
        precondition(resumed.rounds.flatMap { $0.sourcePages ?? [] } == sent)
        resumed.identify(selectionOnly: false)
        precondition(!resumed.busy && keyReads == 6 && HistoryFixture.requests.count == 6)

        // An explicit lookup remains possible even when the term is already in this paper's history.
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 620, height: 750))
        view.document = pdfA
        let page = pdfA.page(at: 0)!
        view.currentSelection = page.selection(for: (page.string! as NSString).range(of: "replication"))
        resumed.attach(view)
        try await scan(resumed, ["replication"], selection: true, usage: (74, 18))
        precondition(resumed.rounds.last!.selection && resumed.terms.count == 3)
        precondition(resumed.progress?.isComplete == true)
        precondition(!HistoryFixture.requests.last!.contains("robustness"))
        first.open(pdfA, scope: scopeA)
        await first.prepareIndex()
        precondition(first.rounds.count == 6 && first.rounds.last!.selection)
        precondition(first.rounds.last!.usage?.totalTokens == 92 && first.rounds.last!.excludedTermCount == 0)
        precondition(first.progress?.isComplete == true)
        first.identify(selectionOnly: false)
        precondition(!first.busy && keyReads == 7 && HistoryFixture.requests.count == 7)
        first.clearHistory()
        precondition(first.rounds.isEmpty && first.terms.isEmpty)
        await first.prepareIndex()
        precondition(first.progress?.completed == 0 && first.progress?.isComplete == false)
        reopened.open(pdfB, scope: scopeB)
        precondition(reopened.terms.map(\.term) == ["variability"])
        reopened.open(pdfA, scope: scopeA)
        precondition(reopened.rounds.isEmpty)
        precondition(VocabularyBook(directory: folder).entries == book.entries)

        // Recompiling a project produces a different PDF. Project keys still distinguish two main.tex files.
        let files = ["A", "B"].map { folder.appendingPathComponent($0).appendingPathComponent("main.tex") }
        for file in files {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        let draft = makePDF([sentences[0], sentences[1]])
        let reordered = makePDF([sentences[1], sentences[0]])
        let revised = makePDF([sentences[1], "We check replication after revising our experimental design."])
        defer { withExtendedLifetime((draft, reordered, revised)) {} }
        resumed.open(draft, scope: .project(files[0]))
        try await scan(resumed, ["replication"], usage: (120, 33))
        let projectID = resumed.rounds[0].id
        precondition(resumed.progress?.isComplete == true)
        resumed.open(reordered, scope: .project(files[0]))
        await resumed.prepareIndex()
        precondition(resumed.progress?.completed == 2 && resumed.progress?.isComplete == true)
        precondition(resumed.rounds.map(\.id) == [projectID])
        precondition(resumed.rounds[0].usage?.totalTokens == 153)
        resumed.open(draft, scope: .project(files[1]))
        await resumed.prepareIndex()
        precondition(resumed.rounds.isEmpty && resumed.progress?.completed == 0)
        first.open(revised, scope: .project(files[0]))
        await first.prepareIndex()
        precondition(first.progress?.completed == 1 && first.progress?.total == 2)
        precondition(first.rounds.map(\.id) == [projectID])
        precondition(keyReads == 8 && HistoryFixture.requests.count == 8)

        // Simulate a filesystem failure after a request starts. Unsaved rounds must follow their paper.
        let historyDir = folder.appendingPathComponent("VocabularyHistory")
        let backup = folder.appendingPathComponent("history-backup")
        let retry = launch()
        retry.open(pdfA, scope: scopeA)
        try await scan(retry, ["robustness"], usage: (240, 23)) {
            try FileManager.default.moveItem(at: historyDir, to: backup)
            try Data("blocked".utf8).write(to: historyDir)
        }
        precondition(retry.needsSave && retry.errorMessage != nil)
        let unsavedID = retry.rounds[0].id
        retry.identify(selectionOnly: false)
        precondition(!retry.busy && keyReads == 9)
        try FileManager.default.removeItem(at: historyDir)
        try FileManager.default.moveItem(at: backup, to: historyDir)
        retry.open(pdfB, scope: scopeB)
        precondition(!retry.needsSave && retry.terms.map(\.term) == ["variability"])
        retry.open(pdfA, scope: scopeA)
        precondition(retry.needsSave && retry.rounds.map(\.id) == [unsavedID])
        retry.saveHistory()
        precondition(!retry.needsSave && retry.errorMessage == nil)
        let restored = launch()
        restored.open(pdfA, scope: scopeA)
        await restored.prepareIndex()
        precondition(restored.progress?.completed == 12)
        precondition(restored.rounds.map(\.id) == [unsavedID])
        precondition(restored.rounds[0].usage?.totalTokens == 263)
        precondition(keyReads == 9 && HistoryFixture.requests.count == 9)

        let filesOnDisk = try FileManager.default.contentsOfDirectory(
            at: historyDir, includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" }
        func archiveURL(for id: UUID) throws -> URL {
            try filesOnDisk.first { file in
                let bytes = try Data(contentsOf: file)
                precondition(bytes.range(of: Data("synthetic-history-credential".utf8)) == nil)
                return bytes.range(of: Data(id.uuidString.utf8)) != nil
            }!
        }
        // The old PDF sampler spread the first round over 12 anchor pages.
        // With a matching content hash, resume from the unvisited pages only.
        let pdfArchive = try archiveURL(for: unsavedID)
        let projectArchive = try archiveURL(for: projectID)
        var oldPDF = try JSONSerialization.jsonObject(with: Data(contentsOf: pdfArchive)) as! [String: Any]
        var oldRounds = oldPDF["rounds"] as! [[String: Any]]
        oldRounds[0]["sourceIDs"] = nil
        oldRounds[0]["sourcePages"] = nil
        for flag in ["selection", "truncated"] {
            var incomplete = oldRounds[0]
            incomplete["id"] = UUID().uuidString
            incomplete[flag] = true
            oldRounds.append(incomplete)
        }
        oldPDF["rounds"] = oldRounds
        try JSONSerialization.data(withJSONObject: oldPDF).write(to: pdfArchive)
        let upgraded = launch()
        upgraded.open(pdfA, scope: scopeA)
        await upgraded.prepareIndex()
        precondition(upgraded.progress?.completed == 12 && upgraded.progress?.restoredLegacy == true)
        let anchors = Set((0..<12).map { 1 + $0 * 48 / 11 })
        let missing = (1...49).filter { !anchors.contains($0) }
        precondition(upgraded.progress?.next?.pages.keys.sorted() == Array(missing.prefix(12)))
        precondition(keyReads == 9 && HistoryFixture.requests.count == 9)
        upgraded.clearHistory()
        await upgraded.prepareIndex()
        precondition(upgraded.progress?.completed == 0 && upgraded.progress?.restoredLegacy == false)

        // A 2.6.0 project may have changed since compilation. Keep old words but don't infer coverage.
        var archive = try JSONSerialization.jsonObject(with: Data(contentsOf: projectArchive)) as! [String: Any]
        var rounds = archive["rounds"] as! [[String: Any]]
        rounds[0]["usage"] = nil
        rounds[0]["criteria"] = nil
        rounds[0]["excludedTermCount"] = nil
        rounds[0]["sourceIDs"] = nil
        rounds[0]["sourcePages"] = nil
        archive["rounds"] = rounds
        try JSONSerialization.data(withJSONObject: archive).write(to: projectArchive)
        let legacy = launch()
        legacy.open(draft, scope: .project(files[0]))
        await legacy.prepareIndex()
        precondition(legacy.progress?.completed == 0 && legacy.progress?.total == 2)
        precondition(legacy.rounds.map(\.id) == [projectID] && legacy.terms.map(\.term) == ["replication"])
        precondition(legacy.rounds[0].usage == nil && legacy.rounds[0].excludedTermCount == nil)
        precondition(keyReads == 9 && HistoryFixture.requests.count == 9)
        try await scan(legacy, ["variability"], usage: (142, 24))
        legacy.open(nil)
        legacy.open(draft, scope: .project(files[0]))
        await legacy.prepareIndex()
        precondition(legacy.progress?.isComplete == true)
        precondition(legacy.rounds.map { $0.usage?.totalTokens } == [nil, 166])
        precondition(legacy.rounds.map(\.excludedTermCount) == [nil, 1])
        legacy.open(revised, scope: .project(files[0]))
        try await scan(legacy, ["replication"])
        precondition(Set(HistoryFixture.excerpts.last!.keys) == [2])
        precondition(legacy.progress?.isComplete == true)

        // Damaged history must not be silently reset by a new paid request.
        let damaged = Data("{".utf8)
        try damaged.write(to: projectArchive)
        let protected = launch()
        protected.open(pdfB, scope: .project(files[0]))
        protected.identify(selectionOnly: false)
        precondition(protected.historyUnavailable && protected.errorMessage != nil && !protected.busy)
        precondition(keyReads == 11 && HistoryFixture.requests.count == 11)
        let after = try Data(contentsOf: projectArchive)
        precondition(after == damaged)

        // A new profile can revisit a known batch without advancing, clearing, or
        // overwriting the original scan. No request may leak into another revision.
        let revisiting = launch()
        let scope = VocabularyScope.project(folder.appendingPathComponent("new-draft.tex"))
        revisiting.open(pdfA, scope: scope)
        try await scan(revisiting, ["replication"])
        let original = revisiting.rounds[0]
        let oldDocument = revisiting.documentID
        let pending = revisiting.progress?.next?.sourceIDs
        let initialPages = HistoryFixture.excerpts.last!
        let profile = VocabularyCriteria(level: .academic, focus: .wordsOnly)
        precondition(revisiting.replayBatch(for: original)?.pages == initialPages)
        HistoryFixture.respond(with: ["robustness"], usage: (180, 30))
        revisiting.reselect(roundID: original.id, documentID: oldDocument, criteria: profile)
        for _ in 0..<500 {
            if !revisiting.busy { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(HistoryFixture.excerpts.last == initialPages && HistoryFixture.requests.count == 13)
        precondition(revisiting.rounds[1].excludedTermCount == 0)
        let restoredReview = launch()
        restoredReview.open(pdfA, scope: scope)
        await restoredReview.prepareIndex()
        precondition(restoredReview.rounds.count == 2 && restoredReview.rounds[0].id == original.id)
        let second = restoredReview.rounds[1]
        precondition(second.reselectedFrom == original.id && second.criteria == profile && second.usage?.totalTokens == 210)
        precondition(restoredReview.progress?.completed == 12 && restoredReview.progress?.next?.sourceIDs == pending)
        restoredReview.open(revised, scope: scope)
        await restoredReview.prepareIndex()
        precondition(restoredReview.replayBatch(for: original) == nil)
        restoredReview.reselect(roundID: original.id, documentID: oldDocument, criteria: profile)
        restoredReview.reselect(roundID: original.id, documentID: restoredReview.documentID, criteria: profile)
        precondition(!restoredReview.busy && keyReads == 13 && HistoryFixture.requests.count == 13)
        print("Vocabulary history checks passed.")
    }

    private static func scan(_ model: VocabularyDiscovery, _ words: [String], selection: Bool = false,
                             usage: (input: Int, output: Int)? = nil,
                             afterStart: (() throws -> Void)? = nil) async throws {
        await model.prepareIndex()
        let previous = model.rounds.count
        let calls = HistoryFixture.requests.count
        HistoryFixture.respond(with: words, usage: usage)
        model.identify(selectionOnly: selection)
        try afterStart?()
        for _ in 0..<500 {
            if !model.busy { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(!model.busy && model.rounds.count == previous + 1, model.errorMessage ?? "Missing round")
        precondition(HistoryFixture.requests.count == calls + 1)
        let actual = model.rounds.last!.usage
        if let usage {
            precondition(actual?.inputTokens == usage.input && actual?.outputTokens == usage.output)
            precondition(actual?.totalTokens == usage.input + usage.output)
        } else {
            precondition(actual == nil)
        }
    }

    private static func makePDF(_ sentences: [String]) -> PDFDocument {
        let data = NSMutableData()
        var bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = CGContext(consumer: CGDataConsumer(data: data as CFMutableData)!, mediaBox: &bounds, nil)!
        let font = CTFontCreateWithName("TimesNewRomanPSMT" as CFString, 12, nil)
        for sentence in sentences {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 55, y: 620)
            let line = CFAttributedStringCreate(nil, sentence as CFString, [kCTFontAttributeName: font] as CFDictionary)!
            CTLineDraw(CTLineCreateWithAttributedString(line), context)
            context.endPDFPage()
        }
        context.closePDF()
        return PDFDocument(data: data as Data)!
    }
}
