import Combine
import Foundation

struct VocabularyTerm: Codable, Equatable, Sendable {
    let term: String
    let meaning: String
    let example: String
    let page: Int
    var use: String?
    var abbreviation: String?

    var isSingleWord: Bool { !term.contains(where: \.isWhitespace) }
    var displayTerm: String { abbreviation.map { "\(term) (\($0))" } ?? term }
}

struct VocabularyEntry: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let word: VocabularyTerm
    let source: String
    var mastered: Bool
    var attempts = 0
    var correct = 0
    var nextReview = Date()
    var lastReview: Date?
    var streak = 0
}

/// One book shared by the reading and writing windows. The API never receives this ledger.
@MainActor
final class VocabularyBook: ObservableObject {
    @Published private(set) var entries: [VocabularyEntry] = []
    @Published var errorMessage: String?

    private let file: URL
    private var savedData: Data?
    private var loadFailed = false
    private static let intervals = [1, 3, 7, 14, 30]

    private struct Archive: Codable {
        let version: Int
        let entries: [VocabularyEntry]
    }

    init(directory: URL) {
        file = directory.appendingPathComponent("Vocabulary.json")
        do {
            guard let data = try onDisk() else { return }
            let archive = try JSONDecoder().decode(Archive.self, from: data)
            var seen = Set<String>()
            guard archive.version == 1, archive.entries.allSatisfy({ entry in
                !entry.id.isEmpty && entry.id == Self.key(entry.word.term) && seen.insert(entry.id).inserted
                    && entry.word.page > 0 && !entry.word.meaning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && entry.attempts < Int.max && entry.attempts >= entry.correct
                    && entry.correct >= entry.streak && entry.streak >= 0
            }) else { throw CocoaError(.fileReadCorruptFile) }
            savedData = data
            entries = archive.entries
        } catch {
            loadFailed = true
            errorMessage = "无法读取单词本，已停止写入以保护原记录。请检查 Vocabulary.json 或从备份恢复后重新打开纸间。"
        }
    }

    func entry(for term: String) -> VocabularyEntry? {
        let id = Self.key(term)
        return entries.first { $0.id == id }
    }

    func add(_ word: VocabularyTerm, source: String, mastered: Bool = false) {
        let id = Self.key(word.term)
        guard !id.isEmpty, !word.meaning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, word.page > 0 else {
            errorMessage = "词条缺少英文、释义或原文页码，未能加入单词本。"
            return
        }
        guard !entries.contains(where: { $0.id == id }) else {
            if mastered { setMastered(true, id: id) }
            return
        }
        let entry = VocabularyEntry(id: id, word: word, source: source, mastered: mastered)
        save([entry] + entries)
    }

    func setMastered(_ value: Bool, id: String) {
        guard let index = entries.firstIndex(where: { $0.id == id }), entries[index].mastered != value else { return }
        var edited = entries
        edited[index].mastered = value
        if !value { edited[index].nextReview = Date() }
        save(edited)
    }

    func remove(id: String) {
        guard entries.contains(where: { $0.id == id }) else { return }
        save(entries.filter { $0.id != id })
    }

    func grade(id: String, remembered: Bool, now: Date = Date()) {
        guard let index = entries.firstIndex(where: { $0.id == id }), !entries[index].mastered else { return }
        var edited = entries
        var entry = edited[index]
        entry.lastReview = now
        entry.attempts += 1
        if remembered {
            let days = Self.intervals[min(entry.streak, Self.intervals.count - 1)]
            entry.correct += 1
            entry.streak += 1
            entry.nextReview = Calendar.current.date(byAdding: .day, value: days, to: now)
                ?? now.addingTimeInterval(Double(days) * 86_400)
        } else {
            entry.streak = 0
            entry.nextReview = now.addingTimeInterval(10 * 60)
        }
        edited[index] = entry
        save(edited)
    }

    func reviewQueue(dueOnly: Bool, now: Date = Date()) -> [VocabularyEntry] {
        entries.filter { !$0.mastered && (!dueOnly || $0.nextReview <= now) }
            .sorted { ($0.nextReview, $0.id) < ($1.nextReview, $1.id) }
    }

    /// Normalize PDF typography, retaining the original spelling on the card.
    nonisolated static func key(_ text: String) -> String {
        let normalized = text.precomposedStringWithCompatibilityMapping.lowercased()
            .replacingOccurrences(of: "\u{00AD}", with: "")
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        return normalized.split { $0.isWhitespace || "-‐‑‒–—−".contains($0) }.joined(separator: " ")
    }

    nonisolated static func matches(_ attempt: String, answer: String) -> Bool {
        let guess = key(attempt)
        guard !guess.isEmpty else { return false }
        if guess == key(answer) { return true }
        // A matching Chinese sense suffices. Never accept a substring or one of many guesses.
        guard answer.unicodeScalars.contains(where: { (0x3400...0x9FFF).contains($0.value) }) else { return false }
        return answer.split(whereSeparator: { "，、；;/／,|\n".contains($0) })
            .contains { key(String($0)) == guess }
    }

    private func onDisk() throws -> Data? {
        guard file.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        do {
            return try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private func save(_ edited: [VocabularyEntry]) {
        guard !loadFailed else {
            errorMessage = "单词本读取失败，原记录已保留。请检查 Vocabulary.json 后重新打开纸间。"
            return
        }
        do {
            // Refuse stale edits, including when a backup was restored while the app was running.
            guard try onDisk() == savedData else {
                errorMessage = "单词本文件已在其他地方更改。请重新打开纸间后再试。"
                return
            }
            let data = try JSONEncoder().encode(Archive(version: 1, entries: edited))
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: .atomic)
            savedData = data
            entries = edited
            errorMessage = nil
        } catch {
            errorMessage = "单词本未能保存这次更改。请检查磁盘空间和文件权限后重试。"
        }
    }
}
