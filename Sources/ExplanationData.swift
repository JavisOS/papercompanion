import CryptoKit
import Darwin
import Foundation

struct ExplanationQuote: Codable, Sendable {
    let text: String
    let placements: [MarkPlacement]
    let fileVersion: FileVersion?
    let contentHash: Data?

    init(text: String, placements: [MarkPlacement], fileVersion: FileVersion? = nil, contentHash: Data? = nil) {
        self.text = text
        self.placements = placements
        self.fileVersion = fileVersion
        self.contentHash = contentHash
    }

    var pageNumbers: [Int] {
        let pages = placements.compactMap { placement -> Int? in
            guard placement.page >= 0, placement.page < Int.max else { return nil }
            return placement.page + 1
        }
        return Array(Set(pages)).sorted()
    }
}

struct ExplanationTokenUsage: Codable, Sendable {
    let inputTokens: Int?
    let outputTokens: Int?
    let totalTokens: Int?

    static func summary(_ usage: Self?) -> String {
        let fields = [
            usage?.inputTokens.map { "输入 \($0.formatted())" },
            usage?.outputTokens.map { "输出 \($0.formatted())" },
            usage?.totalTokens.map { "合计 \($0.formatted())" }
        ].compactMap { $0 }
        return fields.isEmpty ? "API 未报告用量" : fields.joined(separator: " · ") + " token"
    }
}

struct ExplanationAPIResult {
    let text: String
    let usage: ExplanationTokenUsage?
    var webSources: [ExplanationWebSource]? = nil
}

struct ExplanationTurnUsage: Codable, Sendable {
    var answer: ExplanationTokenUsage?
    var compaction: ExplanationTokenUsage?
    let performedCompaction: Bool
    var performedAnswer: Bool? = nil
    let compactionCheckpoint: UUID?
}

struct ExplanationPaperExcerpt: Codable, Sendable {
    let page: Int
    let text: String
}

struct ExplanationWebSource: Codable, Hashable, Sendable {
    let url: URL
    let title: String
}

struct ExplanationMessage: Codable, Identifiable, Sendable {
    enum Role: String, Codable, Sendable {
        case question, answer
    }

    let id: UUID
    let role: Role
    let text: String
    let date: Date
    let quote: ExplanationQuote?
    let questionID: UUID?
    let usage: ExplanationTurnUsage?
    let searchedPaper: Bool?
    let paperContextPages: [Int]?
    let webSearchRequested: Bool?
    let webSources: [ExplanationWebSource]?
    var failedAttempts: [ExplanationTurnUsage]?

    init(role: Role, text: String, quote: ExplanationQuote? = nil, questionID: UUID? = nil,
         usage: ExplanationTurnUsage? = nil, searchedPaper: Bool? = nil, paperContextPages: [Int]? = nil,
         webSearchRequested: Bool? = nil, webSources: [ExplanationWebSource]? = nil) {
        id = UUID()
        self.role = role
        self.text = text
        date = Date()
        self.quote = quote
        self.questionID = questionID
        self.usage = usage
        self.searchedPaper = searchedPaper
        self.paperContextPages = paperContextPages
        self.webSearchRequested = webSearchRequested
        self.webSources = webSources
    }
}

struct ExplanationCompaction: Codable {
    let text: String
    let attemptedThroughAnswerID: UUID?
    private let lastMessageID: UUID
    private let digest: Data

    init(text: String, covering messages: ArraySlice<ExplanationMessage>, attemptedThroughAnswerID: UUID? = nil) {
        precondition(!messages.isEmpty)
        self.text = text
        self.attemptedThroughAnswerID = attemptedThroughAnswerID
        self.lastMessageID = messages[messages.index(before: messages.endIndex)].id
        self.digest = Self.fingerprint(messages)
    }

    func coveredCount(in messages: [ExplanationMessage]) -> Int? {
        guard let index = messages.firstIndex(where: { $0.id == lastMessageID }),
              Self.fingerprint(messages[...index]) == digest else { return nil }
        return index + 1
    }

    private static func fingerprint(_ messages: ArraySlice<ExplanationMessage>) -> Data {
        var hash = SHA256()
        for message in messages {
            withUnsafeBytes(of: message.id.uuid) { hash.update(bufferPointer: $0) }
        }
        return Data(hash.finalize())
    }
}

struct ExplanationStore {
    let directory: URL
    private static let filePrefix = "papercompanion-explanation-"
    private static let compactionPrefix = "papercompanion-explanation-summary-"

    init(store: PaperStore, directory: URL? = nil) {
        self.directory = directory ?? store.directory.appendingPathComponent("Explanations", isDirectory: true)
    }

    func load(for entryID: UUID) throws -> [ExplanationMessage] {
        do {
            let data = try Data(contentsOf: file(for: entryID))
            return try JSONDecoder().decode([ExplanationMessage].self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    func save(_ messages: [ExplanationMessage], for entryID: UUID) throws {
        guard !messages.isEmpty else {
            try remove(for: entryID)
            return
        }
        try ensureDirectory()
        try JSONEncoder().encode(messages).write(to: file(for: entryID), options: .atomic)
    }

    func remove(for entryID: UUID) throws {
        try removeCompaction(for: entryID)
        try removeFile(file(for: entryID))
    }

    func loadCompaction(for entryID: UUID) -> ExplanationCompaction? {
        guard let data = try? Data(contentsOf: compactionFile(for: entryID)) else { return nil }
        return try? JSONDecoder().decode(ExplanationCompaction.self, from: data)
    }

    func saveCompaction(_ compaction: ExplanationCompaction, for entryID: UUID) throws {
        try ensureDirectory()
        try JSONEncoder().encode(compaction).write(to: compactionFile(for: entryID), options: .atomic)
    }

    func removeCompaction(for entryID: UUID) throws {
        try removeFile(compactionFile(for: entryID))
    }

    private func removeFile(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        }
    }

    private func file(for entryID: UUID) -> URL {
        directory.appendingPathComponent(Self.filePrefix + entryID.uuidString).appendingPathExtension("json")
    }

    private func compactionFile(for entryID: UUID) -> URL {
        directory.appendingPathComponent(Self.compactionPrefix + entryID.uuidString).appendingPathExtension("json")
    }

    private func ensureDirectory() throws {
        guard directory.isFileURL else { throw ReaderError.message("请选择本机的对话记录文件夹。") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        guard FileManager.default.isWritableFile(atPath: directory.path) else {
            throw ReaderError.message("无法写入所选对话记录文件夹，请检查文件夹权限。")
        }
    }

    func migrate(to target: Self, persist: () throws -> Void) throws -> Bool {
        if sameDirectory(as: target) {
            try persist()
            return true
        }
        try target.ensureDirectory()
        let files = try managedHistoryFiles()
        var verified: [HistoryCopy] = []
        var newlyCopied: [HistoryCopy] = []
        do {
            for source in files {
                let destination = target.directory.appendingPathComponent(source.lastPathComponent)
                let data = try Data(contentsOf: source)
                let copy = HistoryCopy(source: source, destination: destination, digest: SHA256.hash(data: data))
                if FileManager.default.fileExists(atPath: destination.path) {
                    guard copy.matches(destination) else {
                        throw ReaderError.message("所选文件夹已有内容不同的对话记录。请选择其他文件夹。")
                    }
                } else {
                    let temporary = target.directory.appendingPathComponent(".copying-" + UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: temporary) }
                    try data.write(to: temporary, options: .atomic)
                    try FileManager.default.moveItem(at: temporary, to: destination)
                    newlyCopied.append(copy)
                    guard copy.matches(destination) else {
                        throw ReaderError.message("对话记录复制后未通过校验。")
                    }
                }
                verified.append(copy)
            }
            try persist()
        } catch {
            for copy in newlyCopied where copy.matches(copy.destination) {
                try? FileManager.default.removeItem(at: copy.destination)
            }
            throw error
        }

        var cleaned = true
        for copy in verified {
            guard copy.matches(copy.source), copy.matches(copy.destination) else {
                cleaned = false
                continue
            }
            do {
                try FileManager.default.removeItem(at: copy.source)
            } catch {
                cleaned = false
            }
        }
        return cleaned
    }

    private func sameDirectory(as other: Self) -> Bool {
        let original = directory.resolvingSymlinksInPath().path
        let target = other.directory.resolvingSymlinksInPath().path
        if original == target { return true }
        var a = stat()
        var b = stat()
        return stat(original, &a) == 0 && stat(target, &b) == 0
            && a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    private func managedHistoryFiles() throws -> [URL] {
        let fields: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(fields),
                                                              options: [.skipsHiddenFiles])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
        let prefixes = [Self.filePrefix, Self.compactionPrefix]
        return try files.filter { url in
            let stem = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "json", prefixes.contains(where: { prefix in
                stem.hasPrefix(prefix) && UUID(uuidString: String(stem.dropFirst(prefix.count))) != nil
            }) else { return false }
            let values = try url.resourceValues(forKeys: fields)
            return values.isRegularFile == true && values.isSymbolicLink != true
        }
    }

    private struct HistoryCopy {
        let source: URL
        let destination: URL
        let digest: SHA256.Digest

        func matches(_ url: URL) -> Bool {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let data = try? Data(contentsOf: url) else { return false }
            return SHA256.hash(data: data) == digest
        }
    }
}
