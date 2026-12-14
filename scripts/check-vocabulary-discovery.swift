import AppKit
import CoreText
import PDFKit

/// Capture actual API request bodies. Pending requests can finish only by cancellation.
private final class DiscoveryFixture: URLProtocol {
    private static let lock = NSLock()
    private static var requests: [[Int: String]] = []
    private static var stopped = 0
    static var pages: [[Int: String]] { lock.withLock { requests } }
    static var cancellations: Int { lock.withLock { stopped } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { Self.lock.withLock { Self.stopped += 1 } }

    override func startLoading() {
        let url = request.url!
        precondition(url.host == "discovery.example.test" && request.httpMethod == "POST")
        let payload = try! JSONSerialization.jsonObject(with: body()) as! [String: Any]
        let messages = payload["messages"] as! [[String: String]]
        precondition(messages.count == 2 && messages.last?["role"] == "user")
        let excerpts = try! JSONDecoder().decode([Int: String].self, from: Data(messages.last!["content"]!.utf8))
        let number = Self.lock.withLock {
            Self.requests.append(excerpts)
            return Self.requests.count
        }
        let output: String
        switch number {
        case 1:
            output = #"[{"term":"mitigate","meaning":"缓解","page":2},{"term":"account for","meaning":"解释","page":1}]"#
        case 2:
            output = #"[{"term":"Account for","meaning":"考虑到","page":1}]"#
        case 3, 8: output = "malformed response"
        case 4, 5, 6: return
        case 7, 10: output = #"[{"term":"replicate","meaning":"复现","page":1}]"#
        case 9: output = #"[{"term":"researchers","meaning":"研究者","page":1},{"term":"replicate""#
        default: preconditionFailure("Unexpected API request")
        }
        let choice: [String: Any] = ["message": ["content": output], "finish_reason": number == 9 ? "length" : "stop"]
        let data = try! JSONSerialization.data(withJSONObject: ["choices": [choice]])
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() -> Data {
        if let data = request.httpBody { return data }
        let stream = request.httpBodyStream!
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 4096)
        var data = Data()
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}

@main
@MainActor
struct CheckVocabularyDiscovery {
    static func main() async throws {
        _ = NSApplication.shared
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DiscoveryFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let config = APIConfiguration(provider: .relayOpenAI, baseURL: "https://discovery.example.test", model: "fixture")
        var authorized = false
        var credentialReads = 0
        let discovery = VocabularyDiscovery(api: PaperAPI(session: session)) {
            credentialReads += 1
            guard authorized else { throw ReaderError.message("Missing fixture key") }
            return (config, "fixture")
        }

        let lines = ["Our confidential results account for several unexpected trends.",
                     "We mitigate publication bias by using blinded review."]
        let paper = makePDF(lines)
        let draftLine = "Other researchers can replicate this experiment using our code."
        let draft = makePDF([draftLine])
        let pending = makePDF(["We validate the findings in an independent study."])
        defer { withExtendedLifetime((paper, draft, pending)) {} }
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 610, height: 750))
        view.document = paper
        discovery.open(paper)
        discovery.attach(view)
        await discovery.prepareIndex()
        precondition(discovery.progress?.completed == 0 && discovery.progress?.total == 2)
        precondition(credentialReads == 0 && DiscoveryFixture.pages.isEmpty)
        discovery.identify(selectionOnly: true)
        try await wait { !discovery.busy }
        precondition(discovery.errorMessage != nil && !discovery.busy && credentialReads == 0)

        let first = paper.page(at: 0)!
        let second = paper.page(at: 1)!
        let phrase = first.selection(for: (first.string! as NSString).range(of: "account for"))!
        let verb = second.selection(for: (second.string! as NSString).range(of: "mitigate"))!
        view.currentSelection = phrase
        discovery.selectionChanged(in: view)
        try await Task.sleep(for: .milliseconds(100))
        precondition(discovery.hasSelection && credentialReads == 0 && DiscoveryFixture.pages.isEmpty)
        discovery.identify(selectionOnly: true)
        try await wait { !discovery.busy }
        precondition(discovery.errorMessage == "Missing fixture key" && !discovery.busy && DiscoveryFixture.pages.isEmpty)

        authorized = true
        discovery.identify(selectionOnly: false)
        discovery.identify(selectionOnly: false)
        try await wait { !discovery.busy }
        precondition(credentialReads == 2 && DiscoveryFixture.pages == [[1: lines[0], 2: lines[1]]])
        let firstResult = discovery.resultID
        precondition(firstResult != nil && discovery.terms.map(\.term) == ["mitigate", "account for"])
        precondition(discovery.progress?.isComplete == true && discovery.progress?.completed == 2)
        precondition(discovery.progress?.next == nil)
        precondition(discovery.rounds.first?.sourceIDs?.count == 2)
        // A completed paper must not ask for credentials or submit the same text again.
        discovery.identify(selectionOnly: false)
        try await wait { !discovery.busy }
        precondition(credentialReads == 2 && DiscoveryFixture.pages.count == 1 && discovery.resultID == firstResult)

        // A later selection must not expand or change the material already authorized.
        discovery.identify(selectionOnly: true)
        view.currentSelection = verb
        discovery.selectionChanged(in: view)
        try await wait { !discovery.busy }
        precondition(DiscoveryFixture.pages[1] == [1: "account for"])
        precondition(discovery.errorMessage == nil && discovery.resultID != firstResult)
        precondition(discovery.terms.map(\.meaning) == ["考虑到", "缓解"])
        precondition(discovery.progress?.isComplete == true && discovery.rounds.last?.selection == true)
        precondition((discovery.rounds.last?.sourceIDs ?? []).isEmpty)
        let kept = discovery.terms
        let keptID = discovery.resultID

        let twoPages = PDFSelection(document: paper)
        twoPages.add(phrase)
        twoPages.add(verb)
        view.currentSelection = twoPages
        discovery.selectionChanged(in: view)
        discovery.identify(selectionOnly: true)
        try await wait { !discovery.busy }
        precondition(DiscoveryFixture.pages[2] == [1: "account for", 2: "mitigate"])
        precondition(discovery.errorMessage != nil && discovery.terms == kept && discovery.resultID == keptID)

        let baseline = DiscoveryFixture.cancellations
        discovery.identify(selectionOnly: true)
        try await wait { DiscoveryFixture.pages.count == 4 }
        discovery.cancel()
        try await wait { DiscoveryFixture.cancellations == baseline + 1 }
        precondition(!discovery.busy && discovery.errorMessage == nil && discovery.terms == kept)
        precondition(discovery.progress?.isComplete == true)

        // An explicit cancellation and switching away from an in-flight paper must not mark it done.
        discovery.open(pending)
        discovery.identify(selectionOnly: false)
        try await wait { DiscoveryFixture.pages.count == 5 }
        discovery.cancel()
        try await wait { DiscoveryFixture.cancellations == baseline + 2 }
        precondition(discovery.rounds.isEmpty && discovery.progress?.completed == 0)
        discovery.identify(selectionOnly: false)
        try await wait { DiscoveryFixture.pages.count == 6 }
        precondition(DiscoveryFixture.pages[4] == DiscoveryFixture.pages[5])
        discovery.open(draft)
        precondition(discovery.terms.isEmpty && discovery.resultID == nil && !discovery.busy && !discovery.hasSelection)
        discovery.identify(selectionOnly: true) // Stale view still displays the previous paper.
        try await wait { !discovery.busy }
        precondition(discovery.errorMessage != nil && !discovery.busy)
        view.document = draft
        discovery.attach(view)
        try await wait { DiscoveryFixture.cancellations == baseline + 3 }
        await discovery.prepareIndex()
        precondition(DiscoveryFixture.pages.count == 6 && discovery.progress?.total == 1)

        // Looking up a selection in an unfinished paper must not advance the full-text cursor.
        let draftPage = draft.page(at: 0)!
        view.currentSelection = draftPage.selection(for: (draftPage.string! as NSString).range(of: "replicate"))
        discovery.selectionChanged(in: view)
        discovery.identify(selectionOnly: true)
        try await wait { !discovery.busy }
        precondition(DiscoveryFixture.pages[6] == [1: "replicate"] && discovery.progress?.completed == 0)
        precondition(discovery.terms.map(\.term) == ["replicate"] && discovery.errorMessage == nil)

        // An invalid result leaves the passage pending. A partial result can retain words,
        // but must neither mark the passage complete nor retry it without a click.
        discovery.identify(selectionOnly: false)
        try await wait { !discovery.busy }
        precondition(discovery.errorMessage != nil && discovery.rounds.count == 1)
        precondition(discovery.progress?.completed == 0 && DiscoveryFixture.pages[7] == [1: draftLine])
        discovery.identify(selectionOnly: false)
        try await wait { !discovery.busy }
        precondition(discovery.rounds.last?.truncated == true && discovery.rounds.last?.words.first?.term == "researchers")
        precondition(discovery.progress?.completed == 0 && discovery.progress?.isComplete == false)
        precondition(discovery.progress?.next?.retry == true)
        await discovery.prepareIndex()
        precondition(DiscoveryFixture.pages.count == 9)
        discovery.identify(selectionOnly: false)
        try await wait { !discovery.busy }
        precondition(DiscoveryFixture.pages[8] == [1: draftLine] && DiscoveryFixture.pages[9] == [1: draftLine])
        precondition(discovery.progress?.isComplete == true && discovery.rounds.count == 3)
        precondition(discovery.errorMessage == nil && discovery.terms.count == 2)
        let reads = credentialReads
        discovery.identify(selectionOnly: false)
        try await wait { !discovery.busy }
        precondition(credentialReads == reads && DiscoveryFixture.pages.count == 10)

        // A document without eligible prose is not a completed scan.
        let empty = makePDF(["123"])
        view.document = empty
        discovery.open(empty)
        await discovery.prepareIndex()
        precondition(discovery.progress?.total == 0 && discovery.progress?.isComplete == false)
        discovery.identify(selectionOnly: false)
        try await wait { !discovery.busy }
        precondition(credentialReads == reads && DiscoveryFixture.pages.count == 10 && discovery.rounds.isEmpty)
        discovery.open(nil)
        precondition(discovery.terms.isEmpty && discovery.progress == nil && DiscoveryFixture.pages.count == 10)
        print("Vocabulary discovery checks passed.")
    }

    private static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure("Discovery operation timed out")
    }

    private static func makePDF(_ lines: [String]) -> PDFDocument {
        let data = NSMutableData()
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        var bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = CGContext(consumer: consumer, mediaBox: &bounds, nil)!
        let font = CTFontCreateWithName("TimesNewRomanPSMT" as CFString, 12, nil)
        for line in lines {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 60, y: 630)
            let attributed = CFAttributedStringCreate(nil, line as CFString, [kCTFontAttributeName: font] as CFDictionary)!
            CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
            context.endPDFPage()
        }
        context.closePDF()
        return PDFDocument(data: data as Data)!
    }
}
