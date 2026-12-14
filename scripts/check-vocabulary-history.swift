import AppKit
import CoreText
import PDFKit

private final class HistoryFixture: URLProtocol {
    private static let lock = NSLock()
    private static var responses: [Data] = []
    private static var prompts: [String] = []
    static var requests: [String] { lock.withLock { prompts } }

    static func respond(with words: [String], usage: (input: Int, output: Int)?) {
        let items = words.map { ["term": $0, "meaning": "测试释义", "page": "1"] }
        let result = String(decoding: try! JSONSerialization.data(withJSONObject: items), as: UTF8.self)
        var payload: [String: Any] = ["choices": [["message": ["content": result]]]]
        if let usage {
            payload["usage"] = ["prompt_tokens": usage.input, "completion_tokens": usage.output]
        }
        let data = try! JSONSerialization.data(withJSONObject: payload)
        lock.withLock { responses.append(data) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        precondition(url.host == "history.example.test")
        let body = try! JSONSerialization.jsonObject(with: requestBody()) as! [String: Any]
        let messages = body["messages"] as! [[String: String]]
        let data = Self.lock.withLock {
            precondition(!Self.responses.isEmpty, "Unexpected vocabulary request")
            Self.prompts.append(messages.first!["content"]!.lowercased())
            return Self.responses.removeFirst()
        }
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
        let pdfA = makePDF("We test robustness, replication, variability and reproducibility in experiments.")
        let pdfB = makePDF("We measure variability and robustness in a different replication study.")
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
        try await scan(first, ["robustness"], usage: (175, 20))
        precondition(first.rounds[0].excludedTermCount == 0)
        precondition(first.latestNovel.map(\.term) == ["robustness"])
        precondition(!first.rounds[0].selection && !first.rounds[0].truncated)
        let originalID = first.rounds[0].id
        first.open(nil)

        let reopened = launch()
        reopened.open(pdfA, scope: scopeA)
        precondition(reopened.rounds.map(\.id) == [originalID])
        precondition(reopened.terms.map(\.term) == ["robustness"])
        precondition(reopened.rounds[0].usage?.inputTokens == 175 && reopened.rounds[0].usage?.outputTokens == 20)
        precondition(keyReads == 2 && HistoryFixture.requests.count == 2)
        try await scan(reopened, ["ROBUSTNESS", "replication"], usage: (189, 52))
        precondition(reopened.rounds[1].excludedTermCount == 1)
        let prompt = HistoryFixture.requests.last!
        precondition(prompt.contains("robustness") && !prompt.contains("variability"))
        precondition(!prompt.contains("测试释义") && !prompt.contains("separate paper"))
        precondition(reopened.rounds[1].words.count == 2 && reopened.terms.count == 2)
        precondition(reopened.latestNovel.map(\.term) == ["replication"])

        try await scan(reopened, ["replication"])
        precondition(reopened.latestNovel.isEmpty && reopened.terms.count == 2)
        try await scan(reopened, [], usage: (215, 2))
        precondition(reopened.latestNovel.isEmpty && reopened.rounds.last!.words.isEmpty)
        let resumed = launch()
        resumed.open(pdfA, scope: scopeA)
        precondition(resumed.rounds.map(\.id) == reopened.rounds.map(\.id))
        precondition(resumed.terms.count == 2)
        // Missing usage stays unknown, even between two metered rounds.
        precondition(resumed.rounds.map { $0.usage?.totalTokens } == [195, 241, nil, 217])
        precondition(resumed.rounds.map(\.excludedTermCount) == [0, 1, 2, 2])
        try await scan(resumed, ["reproducibility"])
        precondition(resumed.latestNovel.map(\.term) == ["reproducibility"])
        precondition(resumed.terms.count == 3)

        // An explicit lookup remains possible even when the term is already in this paper's history.
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 620, height: 750))
        view.document = pdfA
        let page = pdfA.page(at: 0)!
        view.currentSelection = page.selection(for: (page.string! as NSString).range(of: "replication"))
        resumed.attach(view)
        try await scan(resumed, ["replication"], selection: true, usage: (74, 18))
        precondition(resumed.rounds.last!.selection && resumed.terms.count == 3)
        precondition(!HistoryFixture.requests.last!.contains("robustness"))
        first.open(pdfA, scope: scopeA)
        precondition(first.rounds.count == 6 && first.rounds.last!.selection)
        precondition(first.rounds.last!.usage?.totalTokens == 92 && first.rounds.last!.excludedTermCount == 0)
        first.clearHistory()
        precondition(first.rounds.isEmpty && first.terms.isEmpty)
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
        resumed.open(pdfA, scope: .project(files[0]))
        try await scan(resumed, ["replication"], usage: (120, 33))
        let projectID = resumed.rounds[0].id
        resumed.open(pdfB, scope: .project(files[0]))
        precondition(resumed.rounds.map(\.id) == [projectID])
        precondition(resumed.rounds[0].usage?.totalTokens == 153)
        resumed.open(pdfA, scope: .project(files[1]))
        precondition(resumed.rounds.isEmpty)
        first.open(pdfB, scope: .project(files[0]))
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
        precondition(restored.rounds.map(\.id) == [unsavedID])
        precondition(restored.rounds[0].usage?.totalTokens == 263)
        precondition(keyReads == 9 && HistoryFixture.requests.count == 9)

        // Reconstruct a 2.6.0 history without the new keys, then append a metered round.
        let filesOnDisk = try FileManager.default.contentsOfDirectory(
            at: historyDir, includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" }
        let projectArchive = try filesOnDisk.first { file in
            let bytes = try Data(contentsOf: file)
            precondition(bytes.range(of: Data("synthetic-history-credential".utf8)) == nil)
            return bytes.range(of: Data(projectID.uuidString.utf8)) != nil
        }!
        var archive = try JSONSerialization.jsonObject(with: Data(contentsOf: projectArchive)) as! [String: Any]
        var rounds = archive["rounds"] as! [[String: Any]]
        rounds[0]["usage"] = nil
        rounds[0]["excludedTermCount"] = nil
        archive["rounds"] = rounds
        try JSONSerialization.data(withJSONObject: archive).write(to: projectArchive)
        let legacy = launch()
        legacy.open(pdfA, scope: .project(files[0]))
        precondition(legacy.rounds.map(\.id) == [projectID] && legacy.terms.map(\.term) == ["replication"])
        precondition(legacy.rounds[0].usage == nil && legacy.rounds[0].excludedTermCount == nil)
        precondition(keyReads == 9 && HistoryFixture.requests.count == 9)
        try await scan(legacy, ["variability"], usage: (142, 24))
        legacy.open(nil)
        legacy.open(pdfA, scope: .project(files[0]))
        precondition(legacy.rounds.map { $0.usage?.totalTokens } == [nil, 166])
        precondition(legacy.rounds.map(\.excludedTermCount) == [nil, 1])

        // Damaged history must not be silently reset by a new paid request.
        let damaged = Data("{".utf8)
        try damaged.write(to: projectArchive)
        let protected = launch()
        protected.open(pdfB, scope: .project(files[0]))
        protected.identify(selectionOnly: false)
        precondition(protected.historyUnavailable && protected.errorMessage != nil && !protected.busy)
        precondition(keyReads == 10 && HistoryFixture.requests.count == 10)
        let after = try Data(contentsOf: projectArchive)
        precondition(after == damaged)
        print("Vocabulary history checks passed.")
    }

    private static func scan(_ model: VocabularyDiscovery, _ words: [String], selection: Bool = false,
                             usage: (input: Int, output: Int)? = nil,
                             afterStart: (() throws -> Void)? = nil) async throws {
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

    private static func makePDF(_ sentence: String) -> PDFDocument {
        let data = NSMutableData()
        var bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = CGContext(consumer: CGDataConsumer(data: data as CFMutableData)!, mediaBox: &bounds, nil)!
        context.beginPDFPage(nil)
        context.textPosition = CGPoint(x: 55, y: 620)
        let font = CTFontCreateWithName("TimesNewRomanPSMT" as CFString, 12, nil)
        let line = CFAttributedStringCreate(nil, sentence as CFString, [kCTFontAttributeName: font] as CFDictionary)!
        CTLineDraw(CTLineCreateWithAttributedString(line), context)
        context.endPDFPage()
        context.closePDF()
        return PDFDocument(data: data as Data)!
    }
}
