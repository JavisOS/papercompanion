import Foundation

private final class ContextFixtureProtocol: URLProtocol {
    struct Call {
        let endpoint: URL
        let payload: [String: Any]
        let authorization: String?

        var messages: [[String: String]] {
            (payload["messages"] ?? payload["input"]) as? [[String: String]] ?? []
        }
        var tools: [[String: Any]] { payload["tools"] as? [[String: Any]] ?? [] }
    }

    private static let lock = NSLock()
    private static var replies: [String?] = []
    private static var usages: [[String: Int]?] = []
    private static var truncatedRequests: Set<Int> = []
    private static var responseBodies: [Int: [String: Any]] = [:]
    private static var statusCodes: [Int: Int] = [:]
    private static var captured: [Call] = []

    static func reset(replies: [String?] = [], usages: [[String: Int]?] = [], truncatedRequests: Set<Int> = [],
                      responseBodies: [Int: [String: Any]] = [:], statusCodes: [Int: Int] = [:]) {
        lock.withLock {
            self.replies = replies
            self.usages = usages
            self.truncatedRequests = truncatedRequests
            self.responseBodies = responseBodies
            self.statusCodes = statusCodes
            captured = []
        }
    }

    static func requests() -> [[[String: String]]] {
        calls().map(\.messages)
    }

    static func calls() -> [Call] {
        lock.withLock { captured }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "context.example.test",
              let data = httpBody(),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (reply, usage, truncated, body, status) = Self.lock.withLock {
            let index = Self.captured.count
            Self.captured.append(Call(endpoint: url, payload: payload,
                                      authorization: request.value(forHTTPHeaderField: "Authorization")))
            return (index < Self.replies.count ? Self.replies[index] : "Fixture answer",
                    index < Self.usages.count ? Self.usages[index] : nil, Self.truncatedRequests.contains(index),
                    Self.responseBodies[index], Self.statusCodes[index])
        }
        let response = HTTPURLResponse(url: url, statusCode: status ?? (reply == nil ? 503 : 200),
                                       httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        var result: [String: Any]
        if let body {
            result = body
        } else if request.value(forHTTPHeaderField: "x-api-key") != nil {
            result = ["content": [["type": "text", "text": reply ?? ""]], "stop_reason": truncated ? "max_tokens" : "end_turn"]
        } else {
            result = ["choices": [["message": ["content": reply ?? ""], "finish_reason": truncated ? "length" : "stop"]]]
        }
        if let usage { result["usage"] = usage }
        let dataReply = try! JSONSerialization.data(withJSONObject: result)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: dataReply)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func httpBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 1024)
        var data = Data()
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}

@main
struct CheckExplanationContext {
    private static let config = APIConfiguration(provider: .relayOpenAI, baseURL: "https://context.example.test", model: "fixture")
    private static let key = "fixture-key"
    private static let summaryMarker = "Derived summary marker"

    @MainActor
    static func main() async throws {
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [ContextFixtureProtocol.self]
        let api = PaperAPI(session: URLSession(configuration: sessionConfig))
        try checkPreferences()
        try await checkWireContext(api: api)
        try await checkModelPersistence(api: api)
        try await checkCompressionCooldownAndFailedUsage(api: api)
        try await checkPaperContext(api: api)
        try await checkWebSearch(api: api)
        print("Explanation context checks passed.")
    }

    private static func rounds(_ count: Int, firstLongRounds: Int = 0) -> [ExplanationMessage] {
        (1...count).flatMap { number -> [ExplanationMessage] in
            let question = ExplanationMessage(role: .question, text: "Prior question [\(number)]")
            let longText = number <= firstLongRounds ? String(repeating: "字", count: 2_000) : ""
            return [question, ExplanationMessage(role: .answer, text: "Prior answer [\(number)]" + longText, questionID: question.id)]
        }
    }

    private static func text(_ messages: [[String: String]]) -> String {
        messages.compactMap { $0["content"] }.joined(separator: "\n")
    }

    private static func checkPreferences() throws {
        let legacy = Data(#"{"mode":"local","api":{"provider":"relayOpenAI","baseURL":"","model":""},"explanationFolder":"/existing/folder"}"#.utf8)
        var preferences = try JSONDecoder().decode(ReaderPreferences.self, from: legacy)
        precondition(preferences.resolvedExplanationHistoryRounds == 8 && !preferences.usesExplanationCompaction)
        preferences.explanationHistoryRounds = 0
        preferences.explanationCompactionEnabled = true
        let stored = try JSONEncoder().encode(preferences)
        let restored = try JSONDecoder().decode(ReaderPreferences.self, from: stored)
        precondition(restored.explanationFolder == "/existing/folder")
        precondition(restored.resolvedExplanationHistoryRounds == 0 && !restored.usesExplanationCompaction)
    }

    private static func checkWireContext(api: PaperAPI) async throws {
        let messages = rounds(12)
        let current = ExplanationMessage(role: .question, text: "Current question")
        let conversation = messages + [current]
        ContextFixtureProtocol.reset()
        _ = try await api.explain(conversation: conversation, config: config, key: key)
        _ = try await api.explain(conversation: conversation, config: config, key: key,
                                  historyRounds: 0, compactedHistory: summaryMarker)
        _ = try await api.explain(conversation: conversation, config: config, key: key,
                                  historyRounds: 2, compactedHistory: summaryMarker)
        let payloads = ContextFixtureProtocol.requests()
        precondition(payloads.count == 3)
        let defaultContext = payloads[0].dropFirst().compactMap { $0["content"] }
        precondition(defaultContext == Array(messages.suffix(16)).map(\.text) + [current.text])
        precondition(payloads[1].dropFirst().compactMap { $0["content"] } == [current.text])
        let twoRoundContext = Array(payloads[2].dropFirst())
        precondition(Array(twoRoundContext.dropLast()).compactMap { $0["content"] } == Array(messages.suffix(4)).map(\.text))
        precondition(text(twoRoundContext).contains(summaryMarker))
        precondition(twoRoundContext.last?["role"] == "user")
        let division = PaperAPI.explanationHistorySplit(conversation, historyRounds: 2)
        precondition(division.older.map(\.id) == messages.dropLast(4).map(\.id))
        precondition(division.recent.map(\.id) == (messages.suffix(4) + [current]).map(\.id))

        let missingQuestion = messages.filter { $0.id != messages[22].id } + [current]
        let missingAnswer = messages.filter { $0.id != messages[23].id } + [current]
        ContextFixtureProtocol.reset()
        _ = try await api.explain(conversation: missingQuestion, config: config, key: key, historyRounds: 1)
        _ = try await api.explain(conversation: missingAnswer, config: config, key: key, historyRounds: 1)
        for payload in ContextFixtureProtocol.requests() {
            precondition(payload.dropFirst().compactMap { $0["content"] } == messages[20..<22].map(\.text) + [current.text])
        }

        let oversizedQuestion = ExplanationMessage(role: .question, text: "Large historical question")
        let oversizedAnswer = ExplanationMessage(role: .answer, text: String(repeating: "字", count: 13_000),
                                                 questionID: oversizedQuestion.id)
        let quote = ExplanationQuote(text: "Citation kept with current question", placements: [])
        let questionWithQuote = ExplanationMessage(role: .question, text: "Current question with quote", quote: quote)
        ContextFixtureProtocol.reset()
        _ = try await api.explain(conversation: [oversizedQuestion, oversizedAnswer, questionWithQuote], config: config, key: key)
        let budgetContext = ContextFixtureProtocol.requests()[0]
        precondition(budgetContext.count == 2)
        precondition(text(budgetContext).contains(quote.text) && text(budgetContext).contains(questionWithQuote.text))
        precondition(!text(budgetContext).contains(oversizedQuestion.text))

        let anthropic = APIConfiguration(provider: .relayAnthropic, baseURL: config.baseURL, model: config.model)
        ContextFixtureProtocol.reset(usages: [["input_tokens": 11, "cache_read_input_tokens": 13,
                                               "cache_creation_input_tokens": 17, "output_tokens": 19]])
        let anthropicResult = try await api.explainWithUsage(conversation: [current], config: anthropic, key: key)
        precondition(anthropicResult.usage?.inputTokens == 41 && anthropicResult.usage?.totalTokens == 60)
    }

    @MainActor
    private static func checkModelPersistence(api: PaperAPI) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PaperStore(directory: directory)
        let historyStore = ExplanationStore(store: store)
        let paper = UUID()
        let original = rounds(9)
        try historyStore.save(original, for: paper)

        let model = ExplanationModel(store: store, api: api)
        model.open(documentID: UUID(), entryID: paper)
        ContextFixtureProtocol.reset()
        try await send("Before eight aged-out pairs", model: model, historyRounds: 2, compactHistory: true)
        precondition(ContextFixtureProtocol.requests().count == 1)
        ContextFixtureProtocol.reset(replies: [summaryMarker, "First completed answer"], usages: [
            ["prompt_tokens": 71, "completion_tokens": 11, "total_tokens": 82],
            ["prompt_tokens": 91, "completion_tokens": 15, "total_tokens": 106]
        ])
        try await send("First new question", model: model, historyRounds: 2, compactHistory: true)
        let firstRequests = ContextFixtureProtocol.requests()
        precondition(firstRequests.count == 2)
        precondition(text(firstRequests[0]).contains(original[0].text))
        precondition(text(firstRequests[1]).contains(summaryMarker))
        precondition(!text(firstRequests[1]).contains(original[0].text))
        let saved = try historyStore.load(for: paper)
        precondition(saved.prefix(original.count).map(\.id) == original.map(\.id))
        precondition(saved.count == original.count + 4 && saved.last?.text == "First completed answer")
        let recordedUsage = saved.last?.usage
        precondition(recordedUsage?.answer?.inputTokens == 91 && recordedUsage?.answer?.totalTokens == 106)
        precondition(recordedUsage?.compaction?.outputTokens == 11 && recordedUsage?.compaction?.totalTokens == 82)
        precondition(recordedUsage?.performedCompaction == true && recordedUsage?.performedAnswer == true)

        let reopened = ExplanationModel(store: store, api: api)
        reopened.open(documentID: UUID(), entryID: paper)
        precondition(reopened.messages.map(\.id) == saved.map(\.id))
        ContextFixtureProtocol.reset()
        try await send("Another question after reopen", model: reopened, historyRounds: 2, compactHistory: true)
        let reopenedRequests = ContextFixtureProtocol.requests()
        precondition(reopenedRequests.count == 1)
        precondition(text(reopenedRequests[0]).contains(summaryMarker))
        precondition(reopened.messages.last?.usage?.answer == nil && reopened.messages.last?.usage?.performedAnswer == true)
        precondition(reopened.messages.last?.usage?.performedCompaction == false)

        ContextFixtureProtocol.reset()
        try await send("Only this question", model: reopened, historyRounds: 0, compactHistory: true)
        let zeroRequests = ContextFixtureProtocol.requests()
        precondition(zeroRequests.count == 1)
        precondition(zeroRequests[0].dropFirst().compactMap { $0["content"] } == ["Only this question"])
        precondition(reopened.messages.contains(where: { $0.id == original[0].id }))

        let newFolder = directory.appendingPathComponent("Moved history", isDirectory: true)
        try reopened.changeHistoryDirectory(to: newFolder) {}
        let moved = ExplanationModel(store: store, api: api, historyDirectory: newFolder)
        moved.open(documentID: UUID(), entryID: paper)
        ContextFixtureProtocol.reset()
        try await send("Question after moving history", model: moved, historyRounds: 2, compactHistory: true)
        let movedRequests = ContextFixtureProtocol.requests()
        precondition(movedRequests.count == 1)
        precondition(text(movedRequests[0]).contains(summaryMarker))

        let updatedSummary = "Incrementally updated summary marker"
        for index in 1...4 {
            ContextFixtureProtocol.reset()
            try await send("Await compaction cadence \(index)", model: moved, historyRounds: 2, compactHistory: true)
            precondition(ContextFixtureProtocol.requests().count == 1)
        }
        ContextFixtureProtocol.reset(replies: [updatedSummary, "Answer with updated summary"])
        try await send("Question crossing another batch", model: moved, historyRounds: 2, compactHistory: true)
        let incremental = ContextFixtureProtocol.requests()
        precondition(incremental.count == 2)
        precondition(text(incremental[0]).contains(summaryMarker) && !text(incremental[0]).contains(original[0].text))
        precondition(text(incremental[1]).contains(updatedSummary))

        moved.delete(original[0].id)
        ContextFixtureProtocol.reset()
        try await send("Question after deletion", model: moved, historyRounds: 2, compactHistory: true)
        let deletionRequests = ContextFixtureProtocol.requests()
        precondition(deletionRequests.count == 1, "Deletion removes stale context without breaking the compaction cooldown.")
        precondition(deletionRequests.allSatisfy {
            !text($0).contains(summaryMarker) && !text($0).contains(updatedSummary) && !text($0).contains(original[0].text)
        })
        precondition(!moved.messages.contains(where: { $0.id == original[0].id }))

        moved.clearHistory()
        precondition(moved.messages.isEmpty)
        ContextFixtureProtocol.reset()
        try await send("New conversation after clear", model: moved, historyRounds: 2, compactHistory: true)
        let afterClear = ContextFixtureProtocol.requests()
        precondition(afterClear.count == 1)
        precondition(afterClear[0].dropFirst().compactMap { $0["content"] } == ["New conversation after clear"])
    }

    @MainActor
    private static func checkCompressionCooldownAndFailedUsage(api: PaperAPI) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PaperStore(directory: directory)
        let historyStore = ExplanationStore(store: store)
        let paper = UUID()
        let model = ExplanationModel(store: store, api: api)
        try historyStore.save(rounds(9, firstLongRounds: 7), for: paper)
        model.open(documentID: UUID(), entryID: paper)
        ContextFixtureProtocol.reset()
        try await send("Seven long aged-out rounds", model: model, historyRounds: 2, compactHistory: true)
        precondition(ContextFixtureProtocol.requests().count == 1, "Long old messages cannot trigger an early compression.")

        let backlog = UUID()
        let original = rounds(24)
        try historyStore.save(original, for: backlog)
        model.open(documentID: UUID(), entryID: backlog)
        ContextFixtureProtocol.reset(replies: [String(repeating: "字", count: 1_801), "Truncated reply"], usages: [
            ["prompt_tokens": 101, "completion_tokens": 51],
            ["prompt_tokens": 71, "completion_tokens": 21]
        ], truncatedRequests: [1])
        try await send("Reply that fails after compression fails", model: model, historyRounds: 2, compactHistory: true,
                       expectAnswer: false)
        let firstRequests = ContextFixtureProtocol.requests()
        precondition(firstRequests.count == 2, "Failed compression must still attempt the answer.")
        precondition(text(firstRequests[0]).contains(original[15].text) && !text(firstRequests[0]).contains(original[16].text))
        let saved = try historyStore.load(for: backlog)
        let failed = saved.last?.failedAttempts?.last
        precondition(saved.count == original.count + 1 && saved.last?.role == .question)
        precondition(failed?.answer?.totalTokens == 92 && failed?.compaction?.totalTokens == 152)
        precondition(failed?.performedAnswer == true && failed?.performedCompaction == true)

        let reopened = ExplanationModel(store: store, api: api)
        reopened.open(documentID: UUID(), entryID: backlog)
        ContextFixtureProtocol.reset()
        reopened.retryLastQuestion(config: config, key: key, historyRounds: 2, compactHistory: true)
        try await waitForReply("Retry the last question", model: reopened, expectAnswer: true)
        precondition(ContextFixtureProtocol.requests().count == 1, "The older backlog cannot bypass the saved cooldown.")
        for index in 1...7 {
            ContextFixtureProtocol.reset()
            try await send("Cooldown question \(index)", model: reopened, historyRounds: 2, compactHistory: true)
            precondition(ContextFixtureProtocol.requests().count == 1)
        }
        ContextFixtureProtocol.reset(replies: [summaryMarker, "Answer after eight rounds"])
        try await send("Cooldown elapsed", model: reopened, historyRounds: 2, compactHistory: true)
        precondition(ContextFixtureProtocol.requests().count == 2)
        precondition(reopened.messages.dropLast(17).last?.failedAttempts?.first?.answer?.totalTokens == 92)
    }

    @MainActor
    private static func checkPaperContext(api: PaperAPI) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PaperStore(directory: directory)
        let model = ExplanationModel(store: store, api: api)
        let paper = UUID()
        let marker = "Retrieved passage only for the current question"
        model.open(documentID: UUID(), entryID: paper)
        ContextFixtureProtocol.reset()
        var searches: [String] = []
        try await send("Search around the marked method", model: model, historyRounds: 0, compactHistory: false,
                       paperSearch: { question in
                           searches.append(question.text)
                           return [ExplanationPaperExcerpt(page: 9, text: marker),
                                   ExplanationPaperExcerpt(page: 2, text: "Second passage")]
                       })
        let searched = ContextFixtureProtocol.requests()
        precondition(searches == ["Search around the marked method"] && searched.count == 1)
        let latest = try JSONSerialization.jsonObject(with: Data((searched[0].last?["content"] ?? "").utf8)) as? [String: Any]
        let evidence = latest?["paperContext"] as? [[String: Any]]
        precondition(evidence?.first?["page"] as? Int == 9 && evidence?.first?["text"] as? String == marker)
        precondition(model.messages.last?.paperContextPages == [2, 9])

        ContextFixtureProtocol.reset()
        try await send("Ordinary follow-up", model: model, historyRounds: 8, compactHistory: false)
        precondition(ContextFixtureProtocol.requests().count == 1)
        precondition(!text(ContextFixtureProtocol.requests()[0]).contains(marker))
        let saved = try ExplanationStore(store: store).load(for: paper)
        precondition(saved.first?.searchedPaper == true && saved[2].searchedPaper != true && saved.count == 4)
        let storedText = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
        precondition(!storedText.contains(marker))
    }

    private static func webResponse(answer: String, performedSearch: Bool, sources: [[String: String]] = []) -> [String: Any] {
        var output: [[String: Any]] = []
        if performedSearch {
            output.append(["type": "web_search_call", "status": "completed", "action": ["type": "search"]])
        }
        output.append(["type": "message", "role": "assistant",
                       "content": [["type": "output_text", "text": answer, "annotations": sources]]])
        return ["status": "completed", "output": output,
                "usage": ["input_tokens": 123, "output_tokens": 19, "total_tokens": 142]]
    }

    @MainActor
    private static func checkWebSearch(api: PaperAPI) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PaperStore(directory: directory)
        let historyStore = ExplanationStore(store: store)
        let paper = UUID()
        let relay = APIConfiguration(provider: .relayOpenAI,
                                     baseURL: "https://context.example.test:9443/prefix/v1/chat/completions", model: "fixture")
        let sourceURL = "https://journal.example.test/papers/some-id"
        let citation = ["type": "url_citation", "url": sourceURL, "title": "Research paper"]
        let model = ExplanationModel(store: store, api: api)
        let chatEndpoint = try relay.endpoint()
        try historyStore.save(rounds(10), for: paper)
        model.open(documentID: UUID(), entryID: paper)
        precondition(!model.includeWebSearch)
        model.includeWebSearch = true
        ContextFixtureProtocol.reset(replies: [summaryMarker], responseBodies: [
            1: webResponse(answer: "Answer based on web research", performedSearch: true, sources: [citation])
        ])
        try await send("Find the newest paper on this technique", model: model, historyRounds: 2, compactHistory: true,
                       webSearch: true, requestConfig: relay)
        let web = ContextFixtureProtocol.calls()
        precondition(!model.includeWebSearch, "The search toggle applies only to the question just sent.")
        precondition(web.count == 2 && web[0].endpoint == chatEndpoint && web[0].tools.isEmpty)
        let webEndpoint = web[1].endpoint
        precondition(webEndpoint.path == "/prefix/v1/responses")
        precondition(webEndpoint.host == chatEndpoint.host && webEndpoint.scheme == chatEndpoint.scheme && webEndpoint.port == chatEndpoint.port)
        precondition(web[0].authorization == "Bearer \(key)" && web[1].authorization == "Bearer \(key)")
        precondition(web[1].tools.map { $0["type"] as? String } == ["web_search"])
        precondition(web[1].payload["tool_choice"] as? String == "required")
        let saved = try historyStore.load(for: paper)
        precondition(saved.dropLast().last?.webSearchRequested == true)
        precondition(saved.last?.text == "Answer based on web research" && saved.last?.webSources?.count == 1)
        precondition(saved.last?.usage?.answer?.totalTokens == 142)
        let encoded = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
        precondition(encoded.contains("Research paper") && encoded.replacingOccurrences(of: "\\/", with: "/").contains(sourceURL))

        let reopened = ExplanationModel(store: store, api: api)
        reopened.open(documentID: UUID(), entryID: paper)
        precondition(reopened.messages.last?.webSources?.count == 1 && !reopened.includeWebSearch)
        ContextFixtureProtocol.reset()
        try await send("Explain the last answer", model: reopened, historyRounds: 2, compactHistory: false, requestConfig: relay)
        let ordinary = ContextFixtureProtocol.calls()
        precondition(ordinary.count == 1 && ordinary[0].endpoint == chatEndpoint && ordinary[0].tools.isEmpty)
        precondition(!text(ordinary[0].messages).contains(sourceURL) && reopened.messages.last?.webSources == nil)

        ContextFixtureProtocol.reset(responseBodies: [
            0: webResponse(answer: "Unverified answer with an invented citation", performedSearch: false, sources: [citation])
        ])
        try await send("Do not accept an answer without an executed search", model: reopened, historyRounds: 2, compactHistory: false,
                       webSearch: true, requestConfig: relay, expectAnswer: false)
        precondition(ContextFixtureProtocol.calls().count == 1, "A missing tool execution cannot silently fall back to a plain answer.")
        precondition(reopened.messages.last?.webSearchRequested == true)
        let failedID = reopened.messages.last?.id
        let countBeforeRetry = reopened.messages.count
        ContextFixtureProtocol.reset()
        reopened.retryLastQuestion(config: relay, key: key, historyRounds: 2, withoutWebSearch: true)
        try await waitForReply("Explicitly retry without web search", model: reopened, expectAnswer: true)
        let retry = ContextFixtureProtocol.calls()
        precondition(retry.count == 1 && retry[0].endpoint == chatEndpoint && retry[0].tools.isEmpty)
        precondition(reopened.messages.count == countBeforeRetry + 1 && reopened.messages.last?.questionID == failedID)
        precondition(reopened.messages.last?.webSources == nil)

        ContextFixtureProtocol.reset(statusCodes: [0: 400])
        try await send("Unsupported provider search", model: reopened, historyRounds: 2, compactHistory: false,
                       webSearch: true, requestConfig: relay, expectAnswer: false)
        precondition(ContextFixtureProtocol.calls().count == 1 && ContextFixtureProtocol.calls()[0].endpoint == webEndpoint)

        ContextFixtureProtocol.reset(responseBodies: [0: webResponse(answer: "Search completed with no citations", performedSearch: true)])
        try await send("Search again after the failed attempt", model: reopened, historyRounds: 2, compactHistory: false,
                       webSearch: true, requestConfig: relay)
        precondition(reopened.messages.last?.webSources?.isEmpty == true)

        ContextFixtureProtocol.reset()
        let testQuestion = ExplanationMessage(role: .question, text: "请用一句中文解释什么是摘要。")
        _ = try await api.explain(conversation: [testQuestion], config: relay, key: key)
        let connectionTest = ContextFixtureProtocol.calls()
        precondition(connectionTest.count == 1 && connectionTest[0].endpoint == chatEndpoint && connectionTest[0].tools.isEmpty)
    }

    @MainActor
    private static func send(_ question: String, model: ExplanationModel, historyRounds: Int, compactHistory: Bool,
                             paperSearch: ExplanationModel.PaperSearch? = nil, webSearch: Bool = false,
                             requestConfig: APIConfiguration = config, expectAnswer: Bool = true) async throws {
        model.draft = question
        model.send(config: requestConfig, key: key, historyRounds: historyRounds, compactHistory: compactHistory,
                   paperSearch: paperSearch, webSearch: webSearch)
        try await waitForReply(question, model: model, expectAnswer: expectAnswer)
    }

    @MainActor
    private static func waitForReply(_ question: String, model: ExplanationModel, expectAnswer: Bool) async throws {
        let clock = ContinuousClock()
        let timeout = clock.now.advanced(by: .seconds(5))
        while model.isSending && clock.now < timeout {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(!model.isSending, "Request timed out: \(question)")
        if expectAnswer {
            precondition(model.error == nil, model.error ?? "")
            precondition(model.messages.last?.role == .answer, "Missing reply for \(question)")
        } else {
            precondition(model.error != nil && model.messages.last?.role == .question, "Expected a failed reply to \(question)")
        }
    }
}
