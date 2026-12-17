import CryptoKit
import Foundation

/// PDF snapshots already have a content digest. A writing project instead keeps
/// the same identity across recompilations, even when PDF metadata changes.
enum VocabularyScope: Hashable {
    case pdf(Data)
    case project(URL)

    fileprivate var filename: String {
        let digest: Data
        let prefix: String
        switch self {
        case .pdf(let hash):
            digest = hash
            prefix = "pdf"
        case .project(let main):
            let path = main.standardizedFileURL.resolvingSymlinksInPath().path
            digest = Data(SHA256.hash(data: Data(path.utf8)))
            prefix = "tex"
        }
        return prefix + "-" + digest.map { String(format: "%02x", $0) }.joined() + ".json"
    }
}

struct VocabularyRound: Identifiable, Codable {
    let id: UUID
    let date: Date
    let selection: Bool
    let truncated: Bool
    let words: [VocabularyTerm]
    // A missing count identifies a pre-2.6.1 record. Zero means no history was sent.
    let usage: ExplanationTokenUsage?
    let excludedTermCount: Int?
    // Only fingerprints and page numbers are retained, never a copy of the request text.
    // A nil sourceIDs field on a whole-paper request identifies an older sampling round.
    let sourceIDs: [String]?
    let sourcePages: [Int]?
    var criteria: VocabularyCriteria?
    var reselectedFrom: UUID?
}

/// Separate from Vocabulary.json: clearing a paper's suggestions never resets study progress.
final class VocabularyHistory {
    private struct Archive: Codable {
        let version: Int
        let rounds: [VocabularyRound]
    }

    private let url: URL
    private var original: Data?

    init(directory: URL, scope: VocabularyScope) {
        url = directory.appendingPathComponent("VocabularyHistory", isDirectory: true)
            .appendingPathComponent(scope.filename)
    }

    private func contents() throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    func load() throws -> [VocabularyRound] {
        guard let data = try contents() else {
            original = nil
            return []
        }
        let archive = try JSONDecoder().decode(Archive.self, from: data)
        var ids = Set<UUID>()
        guard archive.version == 1, archive.rounds.allSatisfy({ round in
            var keys = Set<String>()
            return ids.insert(round.id).inserted && round.words.allSatisfy { word in
                let key = VocabularyBook.key(word.term)
                return !key.isEmpty && keys.insert(key).inserted && word.page > 0 && !word.meaning.isEmpty
            }
        }) else { throw CocoaError(.fileReadCorruptFile) }
        original = data
        return archive.rounds
    }

    func checkUnchanged() throws {
        guard try contents() == original else {
            throw ReaderError.message("识别记录已在其他地方更改，请重新打开论文。")
        }
    }

    func save(_ rounds: [VocabularyRound]) throws {
        try checkUnchanged()
        if rounds.isEmpty {
            if original != nil { try FileManager.default.removeItem(at: url) }
            original = nil
            return
        }
        let data = try JSONEncoder().encode(Archive(version: 1, rounds: rounds))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
        original = data
    }
}
