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
        let prompt = (payload["system"] as? String) ?? messages.first!["content"]!
        precondition(!prompt.contains("16 expressions") && !prompt.contains("16 items"))
        if pages.count == 1, let probe = pages[13] {
            precondition(prompt.contains("transfer test") && !prompt.contains("at most ten words"))
            if probe.contains("Reading") {
                precondition(prompt.contains("new to papers") && prompt.contains("single words only"))
            } else if probe.contains("Writing") {
                precondition(prompt.contains("general English") && prompt.contains("only multiword expressions"))
            } else {
                precondition(prompt.contains("experienced researcher") && prompt.contains("without any quota"))
                precondition(prompt.contains("idiom") && prompt.contains("full names") && prompt.contains("SINGLE words"))
            }
            if url.path.hasSuffix("/messages") {
                output = ["content": [["type": "text", "text": "[]"]]]
            } else {
                output = ["choices": [["message": ["content": "[]"]]]]
            }
        } else if pages.count == 1, pages[9] != nil {
            let reply = "```json\n" + #"[{"term":"bias","meaning":"偏差 \"} ]\"","page":9},{"term":"phantom","meaning":"虚构","page":9},{"term":"mitigate","meaning":"缓"#
            if url.path.hasSuffix("/messages") {
                output = ["stop_reason": "max_tokens", "content": [["type": "text", "text": reply]],
                          "usage": ["input_tokens": 20, "cache_read_input_tokens": 70,
                                    "cache_creation_input_tokens": 10, "output_tokens": 42]]
            } else {
                output = ["choices": [["message": ["content": reply], "finish_reason": "length"]],
                          "usage": ["prompt_cache_hit_tokens": 70, "prompt_cache_miss_tokens": 30,
                                    "completion_tokens": 42]]
            }
        } else if pages.count == 1, pages[10] != nil {
            output = ["choices": [["message": ["content": "not valid JSON"]]], "usage": ["total_tokens": 77]]
        } else if pages.count == 1, pages[11] != nil {
            let entries: [[String: Any]] = (0..<240).map {
                ["term": "word\($0)", "meaning": String(repeating: "测试释义", count: 22), "page": 11]
            }
            let reply = try! JSONSerialization.data(withJSONObject: entries)
            precondition(reply.count > 64_000)
            output = ["choices": [["message": ["content": String(decoding: reply, as: UTF8.self)]]]]
        } else if pages.count == 1, let page = pages[12] {
            // Every word except the sentinel occurs in the excerpt. The limit applies
            // to the encoded list, including quotes, commas and brackets.
            let list = prompt.split(separator: "\n").last!
            let sent = try! JSONDecoder().decode([String].self, from: Data(list.utf8))
            precondition(sent.count == 399 && list.count == 3_991)
            precondition(sent == page.split(separator: " ").prefix(sent.count).map(String.init))
            precondition(!prompt.contains("private"))
            output = ["choices": [["message": ["content": "[]"]]], "usage": ["total_tokens": 1_234]]
        } else if pages.count == 1, pages[7] != nil {
            guard let last = prompt.split(separator: "\n").last,
                  let omitted = try? JSONDecoder().decode([String].self, from: Data(last.utf8)) else {
                preconditionFailure("Missing exclusions")
            }
            precondition(omitted == ["ACCOUNT FOR", "confounding"])
            precondition(!prompt.contains("private") && !prompt.contains("旧记录"))
            output = ["choices": [["message": ["content": #"[{"term":"variance","meaning":"方差","page":7}]"#]]],
                      "usage": ["prompt_tokens": 123, "completion_tokens": 45, "total_tokens": 168]]
        } else if url.path.hasSuffix("/messages") {
            precondition(pages == [8: "thus"])
            precondition((payload["system"] as? String)?.contains("single word") == true)
            precondition(!prompt.contains("thus") && !prompt.contains("private"))
            output = ["content": [["type": "text", "text": #"[{"term":"thus","meaning":"因此","page":"8"}]"#]]]
        } else {
            precondition(pages.count == 1 && pages[1]?.contains("account for") == true)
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
        let index = try await VocabularyIndex.build(makePDF())
        let batch = index.progress(covered: [], truncated: [], includeLegacy: false).next!
        let pages = batch.pages
        // The same sentence is printed throughout all 23 pages. Pay for it once.
        precondition(pages == [1: "We account for confounding factors in the analysis of variance."])
        precondition(index.progress(covered: Set(batch.sourceIDs), truncated: [], includeLegacy: false).isComplete)
        precondition(!pages.values.contains { $0.contains("055") || $0.contains("footnote") || $0.contains("bibliography") })
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VocabularyFixture.self]
        let api = PaperAPI(session: URLSession(configuration: config))
        var service = APIConfiguration(provider: .relayOpenAI, baseURL: "https://vocabulary.example.test", model: "fixture")
        let words = try await VocabularyExtraction.identify(pages: pages, configuration: service, key: "fixture", api: api)
        precondition(words.count == 1 && words.first?.term == "account for")
        precondition(words.first?.example == "We account for confounding factors in the analysis of variance.")
        let largeInput = (0..<240).map { "word\($0)" }.joined(separator: " ")
        let many = try await VocabularyExtraction.discover(pages: [11: largeInput], configuration: service, key: "fixture",
                                                          api: api, selection: false, excluding: [])
        precondition(many.words.count == 240 && many.words.last?.term == "word239" && !many.truncated)
        precondition(many.usage == nil && many.excludedTermCount == 0)
        let next = try await VocabularyExtraction.discover(
            pages: [7: "We account for confounding factors in the analysis of variance."],
            configuration: service, key: "fixture", api: api, selection: false,
            excluding: ["ACCOUNT FOR", "account-for", "account for", "confounding", "count", "private", "旧记录"]
        )
        precondition(next.words.map(\.term) == ["variance"] && !next.truncated)
        precondition(next.excludedTermCount == 2)
        precondition(next.usage?.inputTokens == 123 && next.usage?.outputTokens == 45 && next.usage?.totalTokens == 168)
        let history = (100...899).map { "term\($0)" }
        let capped = try await VocabularyExtraction.discover(
            pages: [12: history.joined(separator: " ")], configuration: service, key: "fixture",
            api: api, selection: false, excluding: ["private"] + history
        )
        precondition(capped.excludedTermCount == 399) // 7 characters + quotes + comma, plus 1 bracket.
        precondition(capped.words.isEmpty && capped.usage?.totalTokens == 1_234)
        precondition(capped.usage?.inputTokens == nil && capped.usage?.outputTokens == nil)
        do {
            _ = try await VocabularyExtraction.discover(pages: [10: "We estimate variance."], configuration: service,
                                                        key: "fixture", api: api, selection: false, excluding: [])
            preconditionFailure("Malformed vocabulary response accepted")
        } catch let error as ExplanationAPIFailure {
            precondition(error.usage?.totalTokens == 77)
        }
        let selected: [Int: String] = [9: "We mitigate publication bias."]
        for provider in [APIProvider.relayOpenAI, .relayAnthropic] {
            service.provider = provider
            let partial = try await VocabularyExtraction.discover(
                pages: selected, configuration: service, key: "fixture", api: api, selection: true, excluding: []
            )
            precondition(partial.truncated && partial.words.map(\.term) == ["bias"])
            precondition(partial.usage?.inputTokens == 100 && partial.usage?.outputTokens == 42)
            precondition(partial.usage?.totalTokens == 142 && partial.excludedTermCount == 0)
            // All other uses of PaperAPI must continue to reject partial answers.
            do {
                _ = try await api.complete(instructions: "Test", text: #"{"9":"We mitigate publication bias."}"#,
                                           config: service, key: "fixture")
                preconditionFailure("Truncated ordinary completion was accepted")
            } catch is ExplanationAPIFailure {}
        }
        let selection = try await VocabularyExtraction.discover(pages: [8: "thus"], configuration: service,
                                                                 key: "fixture", api: api, selection: true,
                                                                 excluding: ["thus", "private"])
        precondition(selection.words == [VocabularyTerm(term: "thus", meaning: "因此", example: "thus", page: 8)])
        precondition(selection.excludedTermCount == 0 && selection.usage == nil)
        do {
            _ = try await VocabularyExtraction.identify(pages: [1: String(repeating: "A", count: 12_001)],
                                                         configuration: service, key: "fixture", api: api, selection: true)
            preconditionFailure("Oversized input was sent")
        } catch is ReaderError {}
        let emptyPDF = try await VocabularyIndex.build(PDFDocument())
        let blank = emptyPDF.progress(covered: [], truncated: [], includeLegacy: false)
        precondition(!blank.isComplete && blank.next == nil && blank.total == 0)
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
        precondition(VocabularyFixture.count == 10)
        for (probe, criteria) in [
            ("Reading", VocabularyCriteria(level: .foundation, focus: .wordsOnly)),
            ("Writing", VocabularyCriteria(level: .academic, focus: .phrasesOnly)),
            ("Balanced", VocabularyCriteria())
        ] {
            for provider in [APIProvider.relayOpenAI, .relayAnthropic] {
                service.provider = provider
                _ = try await VocabularyExtraction.discover(pages: [13: probe], configuration: service, key: "fixture",
                                                           api: api, selection: false, excluding: [], criteria: criteria)
            }
        }
        precondition(VocabularyFixture.count == 16)
        try checkLearningCriteria()
        print("Vocabulary extraction checks passed.")
    }

    private static func checkLearningCriteria() throws {
        let source = """
            We rule out selection bias when analyzing resource sharing interfaces (RSI).
            Changes in model size can exacerbate early errors. We discuss whether the effect is real.
            The predicted duration of the next flight varies. Replacing n seats with beds costs extra.
            PCA (principal component analysis) and latent variables can co-occur.
            It is worth noting that prior work did not account for measurement error.
            """
        let terms = ["rule out", "selection bias", "resource sharing interfaces (FAKE)", "model size",
                     "exacerbate", "early errors", "whether the effect is real", "predicted duration of the next flight",
                     "replacing n seats with beds", "principal component analysis", "co-occur",
                     "it is worth noting that", "model", "the"]
        let items = terms.map { ["term": $0, "page": "1", "meaning": "测试含义", "use": "描述结果及其适用条件"] }
        let text = String(decoding: try JSONSerialization.data(withJSONObject: items), as: UTF8.self)
        let verified = try VocabularyExtraction.parse(text, pages: [1: source])
        precondition(verified.count == terms.count)
        let recommendations = VocabularyCriteria().curated(verified)
        precondition(recommendations.map(\.displayTerm) == [
            "rule out", "selection bias", "resource sharing interfaces (RSI)", "exacerbate",
            "principal component analysis (PCA)", "co-occur", "it is worth noting that"
        ])
        precondition(recommendations[0].use != nil && recommendations[3].use == nil)
        let onlyWords = VocabularyCriteria(focus: .wordsOnly).curated(verified)
        precondition(onlyWords.map(\.term) == ["exacerbate", "co-occur"])
        let onlyPhrases = VocabularyCriteria(focus: .phrasesOnly).curated(verified)
        precondition(onlyPhrases == recommendations.filter { !$0.isSingleWord })
        precondition(VocabularyCriteria().curated(onlyPhrases) == onlyPhrases)
        precondition(VocabularyCriteria().curated(onlyWords) == onlyWords)
        precondition(VocabularyCriteria(level: .foundation).curated(verified).contains { $0.term == "model size" })
        precondition(VocabularyCriteria(level: .academic).curated(verified).contains { $0.term == "model" })
        let notDefined = try VocabularyExtraction.parse(
            #"[{"term":"incorrect expansion (XYZ)","meaning":"错误展开","page":1}]"#,
            pages: [1: "An incorrect expansion (ABC) should be ignored."])
        precondition(notDefined.first?.abbreviation == nil)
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
