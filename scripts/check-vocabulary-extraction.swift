import CoreGraphics
import CoreText
import Foundation
import PDFKit

private final class VocabularyFixture: URLProtocol {
    private static let lock = NSLock()
    private static var requests = 0
    static var count: Int { lock.withLock { requests } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, url.host == "vocabulary.example.test",
              let payload = try? JSONSerialization.jsonObject(with: requestBody()) as? [String: Any],
              let messages = payload["messages"] as? [[String: String]], payload["tools"] == nil,
              let last = messages.last?["content"],
              let pages = try? JSONDecoder().decode([Int: String].self, from: Data(last.utf8)) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        Self.lock.withLock { Self.requests += 1 }
        let output: [String: Any]
        if url.path.hasSuffix("/messages") {
            precondition(pages == [8: "thus"])
            precondition((payload["system"] as? String)?.contains("single word") == true)
            output = ["content": [["type": "text", "text": #"[{"term":"thus","meaning":"因此","page":"8"}]"#]]]
        } else {
            precondition(pages.count == 12 && pages[1]?.contains("account for") == true)
            let reply = """
                ```json
                [
                  {"term":"account for","meaning":"解释","page":1,"example":"A fabricated sentence."},
                  {"term":"ACCOUNT FOR","meaning":"解释","page":1},
                  {"term":"count","meaning":"计算","page":1},
                  {"term":"confounding","meaning":"混杂的","page":2},
                  {"term":"variance","meaning":"方差","page":true},
                  {"term":"phantom","meaning":"虚构的","page":1}
                ]
                ```
                """
            output = ["choices": [["message": ["content": reply]]]]
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: output))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func requestBody() -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&bytes, maxLength: bytes.count)
            if n <= 0 { break }
            data.append(contentsOf: bytes.prefix(n))
        }
        return data
    }
}

@main
struct CheckVocabularyExtraction {
    @MainActor
    static func main() async throws {
        let pages = try await VocabularyExtraction.sample(makePDF())
        precondition(pages.count == 12 && pages[1] != nil && pages[23] != nil)
        precondition((10_000...12_000).contains(pages.values.reduce(0) { $0 + $1.count }))
        precondition(!pages.values.contains { $0.contains("055") || $0.contains("footnote") || $0.contains("bibliography") })
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VocabularyFixture.self]
        let api = PaperAPI(session: URLSession(configuration: config))
        var service = APIConfiguration(provider: .relayOpenAI, baseURL: "https://vocabulary.example.test", model: "fixture")
        let words = try await VocabularyExtraction.identify(pages: pages, configuration: service, key: "fixture", api: api)
        precondition(words.count == 1 && words.first?.term == "account for")
        precondition(words.first?.example == "We account for confounding factors in the analysis of variance.")
        service.provider = .relayAnthropic
        let selection = try await VocabularyExtraction.identify(pages: [8: "thus"], configuration: service,
                                                                 key: "fixture", api: api, selection: true)
        precondition(selection == [VocabularyTerm(term: "thus", meaning: "因此", example: "thus", page: 8)])
        do {
            _ = try await VocabularyExtraction.identify(pages: [1: String(repeating: "A", count: 12_001)],
                                                         configuration: service, key: "fixture", api: api, selection: true)
            preconditionFailure("Oversized input was sent")
        } catch is ReaderError {}
        do {
            _ = try await VocabularyExtraction.sample(PDFDocument())
            preconditionFailure("Accepted an empty PDF")
        } catch is ReaderError {}
        for output in ["oops", #"{"term":"thus"}"#, #"[{"term":"thus","meaning":"thus","page":8}]"#,
                       #"[{"term":"thus","meaning":"因此","page":1}]"#, String(repeating: "a", count: 65_000)] {
            do {
                _ = try VocabularyExtraction.parse(output, pages: [8: "thus"])
                preconditionFailure("Invalid response was accepted")
            } catch is ReaderError {}
        }
        let empty = try VocabularyExtraction.parse("[]", pages: [8: "thus"])
        precondition(empty.isEmpty)
        let long = String(repeating: "multiple words ", count: 50)
        let clipped = try VocabularyExtraction.parse(#"[{"term":"robust","meaning":"稳健的","page":5}]"#,
                                                     pages: [5: long + "robust " + long])
        precondition(clipped.first?.example.contains("robust") == true && clipped[0].example.count <= 400)
        precondition(VocabularyFixture.count == 2)
        print("Vocabulary extraction checks passed.")
    }

    private static func makePDF() -> PDFDocument {
        let data = NSMutableData()
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = CGContext(consumer: consumer, mediaBox: &box, nil)!
        let font = CTFontCreateWithName("TimesNewRomanPSMT" as CFString, 10, nil)
        func draw(_ text: String, _ x: CGFloat, _ y: CGFloat) {
            let attributes = [kCTFontAttributeName: font] as CFDictionary
            context.textPosition = CGPoint(x: x, y: y)
            let line = CFAttributedStringCreate(nil, text as CFString, attributes)!
            CTLineDraw(CTLineCreateWithAttributedString(line), context)
        }
        for _ in 1...23 {
            context.beginPDFPage(nil)
            for row in 0..<23 {
                let y = CGFloat(710 - row * 14)
                draw(String(format: "%03d", 55 + row), 22, y)
                draw("We account for confounding factors in the analysis of variance.", 60, y)
            }
            draw("References", 60, 340)
            draw("This bibliography should not be passed to the model.", 60, 315)
            draw("The same footnote appears here on every page.", 60, 32)
            context.endPDFPage()
        }
        context.closePDF()
        return PDFDocument(data: data as Data)!
    }
}
