import AppKit
import PDFKit

private final class WritingKeys: PaperCredentials {
    var authorized = false
    var reads = 0

    func key(for account: String, allowingInteraction: Bool) throws -> String? {
        precondition(!allowingInteraction && account.hasPrefix("https://writing.example.test/v1/"))
        reads += 1
        return authorized ? "fixture" : nil
    }

    func hasKey(for account: String) throws -> Bool { authorized }
    func set(_ key: String?, for account: String) throws { preconditionFailure("Unexpected credential write") }
}

private final class WritingFixture: URLProtocol {
    static let chinese = "准确率可能提高 5%。\n\n仍需验证。"
    static let english = "Accuracy may increase by 5%.\n\nFurther validation is needed."
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        precondition(request.httpMethod == "POST" && url.host == "writing.example.test")
        let payload = try! JSONSerialization.jsonObject(with: body()) as! [String: Any]
        let messages = payload["messages"] as! [[String: String]]
        let anthropic = url.path == "/v1/messages"
        precondition(payload["tools"] == nil)
        let selection = payload["model"] as? String == "selection"
        let input = messages.last!["content"]!
        if selection {
            precondition(["First sentence.", "Second"].contains(input), input)
        } else {
            precondition(messages.last == ["role": "user", "content": Self.chinese])
        }
        let prompt: String
        if anthropic {
            precondition(request.value(forHTTPHeaderField: "x-api-key") == "fixture")
            precondition(messages.count == 1)
            prompt = payload["system"] as! String
        } else {
            precondition(url.path == "/v1/chat/completions")
            precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
            precondition(messages.count == 2 && messages.first?["role"] == "system")
            prompt = messages[0]["content"]!
        }
        if !selection { precondition(prompt.contains("academic English") && prompt.contains("plain text")) }
        let model = payload["model"] as! String
        let output = selection ? (input == "Second" ? "第二" : "第一句。")
            : model == "empty" ? " \n" : " \n" + Self.english + "\n"
        let response: [String: Any]
        if anthropic {
            response = ["content": [["type": "text", "text": output]],
                        "stop_reason": model == "short" ? "max_tokens" : "end_turn"]
        } else {
            response = ["choices": [["message": ["content": output], "finish_reason": model == "short" ? "length" : "stop"]]]
        }
        let status = model == "denied" ? 403 : 200
        let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: response))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() -> Data {
        if let data = request.httpBody { return data }
        let stream = request.httpBodyStream!
        stream.open()
        defer { stream.close() }
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&bytes, maxLength: bytes.count)
            guard count > 0 else { break }
            data.append(contentsOf: bytes.prefix(count))
        }
        return data
    }
}

@main
struct CheckWritingEnglish {
    @MainActor
    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PaperStore(directory: directory)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WritingFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let api = PaperAPI(session: session)

        for provider in [APIProvider.relayOpenAI, .relayAnthropic] {
            let keys = WritingKeys()
            var service = APIConfiguration(provider: provider, baseURL: "https://writing.example.test", model: "test")
            try store.savePreferences(ReaderPreferences(mode: .local, api: service, explanationAPI: APIConfiguration()))
            let reader = ReaderModel(store: store, credentials: keys, api: api)
            let translator = reader.writingTranslation
            let input = "\n" + WritingFixture.chinese + " "

            func reject(_ text: String, _ reason: String) async {
                do {
                    _ = try await translator.translateForWriting(text)
                    preconditionFailure("Accepted unusable writing translation")
                } catch {
                    precondition(error.localizedDescription.contains(reason), error.localizedDescription)
                }
            }
            await reject(" \n", "请输入")
            await reject(String(repeating: "文", count: 14_001), "分段")
            let cancelled = Task { try await translator.translateForWriting(input) }
            cancelled.cancel()
            do { _ = try await cancelled.value; preconditionFailure("Ignored cancellation") }
            catch is CancellationError {}
            precondition(keys.reads == 0)
            await reject(input, "密钥")
            keys.authorized = true
            let english = try await translator.translateForWriting(input)
            precondition(english == WritingFixture.english && keys.reads == 2)
            precondition(translator.preferences.mode == .local && translator.translation.isEmpty)
            keys.authorized = false
            for (model, reason) in [("short", "截断"), ("empty", "可用文本"), ("denied", "拒绝")] {
                service.model = model
                try reader.saveAPI(service, key: "")
                await reject(input, reason)
            }
            precondition(keys.reads == 2, "Authorized session key was not reused")
        }
        try await checkSelection(store: store, api: api)
        print("Writing API translation and PDF selection retention checks passed.")
    }

    @MainActor
    private static func checkSelection(store: PaperStore, api: PaperAPI) async throws {
        _ = NSApplication.shared
        let keys = WritingKeys()
        keys.authorized = true
        let service = APIConfiguration(provider: .relayOpenAI, baseURL: "https://writing.example.test", model: "selection")
        try store.savePreferences(ReaderPreferences(mode: .api, api: service, explanationAPI: APIConfiguration()))
        let reader = ReaderModel(store: store, credentials: keys, api: api)
        let file = store.directory.appendingPathComponent("example.pdf")
        var box = CGRect(x: 0, y: 0, width: 480, height: 320)
        let context = CGContext(file as CFURL, mediaBox: &box, nil)!
        context.beginPDFPage(nil)
        let line = NSAttributedString(string: "First sentence. Second sentence.", attributes: [.font: NSFont(name: "Helvetica", size: 16)!])
        context.textPosition = CGPoint(x: 30, y: 180)
        CTLineDraw(CTLineCreateWithAttributedString(line), context)
        context.endPDFPage()
        context.closePDF()
        reader.importPaper(file, choice: .temporary)
        let view = PDFView(frame: box)
        view.document = reader.current!.document
        reader.attach(view)
        let page = view.document!.page(at: 0)!
        func select(_ text: String) -> PDFSelection {
            page.selection(for: (page.string! as NSString).range(of: text))!
        }
        func wait(_ translator: PDFSelectionTranslator) async throws {
            for _ in 0..<100 where translator.translating { try await Task.sleep(for: .milliseconds(30)) }
            precondition(!translator.translating && translator.translationError == nil, translator.translationError ?? "Timed out")
        }
        view.currentSelection = select("First sentence.")
        reader.changeSelection(from: view)
        try await wait(reader.readerTranslation)
        precondition(reader.hasPDFSelection && reader.translation == "第一句。")
        view.clearSelection()
        reader.changeSelection(from: view)
        precondition(!reader.hasPDFSelection && reader.translation == "第一句。")
        reader.panel = .vocabulary
        reader.panel = .explanation
        reader.panel = .translation
        precondition(reader.translation == "第一句。" && !reader.translating)
        precondition(!reader.readerTranslation.changeSelection(select(" ")))
        precondition(!reader.readerTranslation.changeSelection(select("First sentence.")))
        precondition(!reader.translating && reader.translation == "第一句。")
        view.currentSelection = select("Second")
        reader.changeSelection(from: view)
        view.clearSelection()
        reader.changeSelection(from: view)
        try await wait(reader.readerTranslation)
        precondition(!reader.hasPDFSelection && reader.translation == "第二")
        let writing = reader.writingTranslation
        precondition(writing.changeSelection(select("First sentence.")))
        precondition(!writing.changeSelection(nil))
        try await wait(writing)
        writing.leaveTranslationPane()
        precondition(writing.translation == "第一句。" && !writing.changeSelection(nil))
        reader.importPaper(file, choice: .temporary)
        precondition(reader.selectionText.isEmpty && reader.translation.isEmpty && writing.translation == "第一句。")
        writing.resetSelection()
        precondition(writing.selectionText.isEmpty && writing.translation.isEmpty)
    }
}
