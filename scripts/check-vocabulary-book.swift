import Foundation

@main
struct CheckVocabularyBook {
    @MainActor
    static func main() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Vocabulary.json")

        // Different PDFs may encode ligatures, spacing, quotes and hyphens differently.
        precondition(VocabularyBook.key("  “State‑of–the-art.”\n") == "state of the art")
        precondition(VocabularyBook.key("the  model’s\ncoefﬁcient") == "the model's coefficient")
        precondition(VocabularyBook.key("base\u{00AD}line") == "baseline")
        precondition(VocabularyBook.matches("Ablation study.", answer: "ablation STUDY"))
        precondition(VocabularyBook.matches("减少", answer: "降低、减少；削弱/减轻"))
        precondition(VocabularyBook.matches("减轻。", answer: "降低、减少；削弱/减轻"))
        precondition(!VocabularyBook.matches("少", answer: "减少"))
        precondition(!VocabularyBook.matches(";", answer: "减少；"))
        precondition(!VocabularyBook.matches("降低、随便", answer: "降低、减少"))

        let original = VocabularyTerm(term: "State-of-the-art", meaning: "最先进的",
                                      example: "We compare against state-of-the-art approaches.", page: 3)
        let variant = VocabularyTerm(term: "STATE of the art", meaning: "前沿", example: "A different context.", page: 8)
        let other = VocabularyTerm(term: "Mitigate", meaning: "减轻", example: "We mitigate bias.", page: 2)
        let id = VocabularyBook.key(original.term)
        let book = VocabularyBook(directory: directory)
        precondition(book.entries.isEmpty && book.errorMessage == nil)
        precondition(!manager.fileExists(atPath: file.path))
        book.add(original, source: "Paper A")
        book.add(variant, source: "Draft B")
        book.add(other, source: "Draft B", mastered: true)
        let restored = VocabularyBook(directory: directory)
        precondition(restored.entries == book.entries && restored.entries.count == 2)
        precondition(restored.entry(for: variant.term)?.source == "Paper A")
        precondition(restored.entry(for: variant.term)?.word == original)
        precondition(restored.entry(for: "mitigate")?.mastered == true)
        precondition(restored.reviewQueue(dueOnly: true).map(\.id) == [id])

        // Freeze time at the first due date to test the boundary and the interval cap.
        var now = restored.reviewQueue(dueOnly: false)[0].nextReview
        for days in [1, 3, 7, 14, 30, 30] {
            restored.grade(id: id, remembered: true, now: now)
            let next = Calendar.current.date(byAdding: .day, value: days, to: now)!
            precondition(restored.entry(for: variant.term)?.nextReview == next)
            precondition(restored.reviewQueue(dueOnly: true, now: next.addingTimeInterval(-1)).isEmpty)
            precondition(restored.reviewQueue(dueOnly: true, now: next).count == 1)
            precondition(restored.reviewQueue(dueOnly: false, now: now).count == 1)
            now = next
        }
        restored.grade(id: id, remembered: false, now: now)
        now = now.addingTimeInterval(600)
        precondition(restored.entry(for: variant.term)?.nextReview == now)
        restored.grade(id: id, remembered: true, now: now)
        precondition(restored.entry(for: variant.term)?.nextReview == Calendar.current.date(byAdding: .day, value: 1, to: now))
        restored.setMastered(true, id: id)
        precondition(restored.reviewQueue(dueOnly: false).isEmpty)
        restored.add(variant, source: "Draft B")
        restored.grade(id: id, remembered: false)
        let again = VocabularyBook(directory: directory)
        precondition(again.entry(for: variant.term)?.mastered == true)
        again.setMastered(false, id: id)
        let resumed = again.reviewQueue(dueOnly: true)[0]
        precondition(resumed.correct == 7 && resumed.attempts == 8 && resumed.lastReview == now)
        again.remove(id: id)
        precondition(VocabularyBook(directory: directory).entry(for: original.term) == nil)

        // Reject stale clients, unavailable storage and corrupt data without publishing a false success.
        let before = try Data(contentsOf: file)
        let previousEntries = restored.entries
        restored.remove(id: "mitigate")
        precondition(restored.errorMessage != nil && restored.entries == previousEntries)
        let after = try Data(contentsOf: file)
        precondition(before == after)
        let damaged = Data("not JSON".utf8)
        try damaged.write(to: file, options: .atomic)
        let unreadable = VocabularyBook(directory: directory)
        precondition(unreadable.errorMessage != nil)
        unreadable.errorMessage = nil
        unreadable.add(original, source: "Paper A")
        precondition(unreadable.errorMessage != nil && unreadable.entries.isEmpty)
        let preserved = try Data(contentsOf: file)
        precondition(preserved == damaged)
        let unavailable = directory.appendingPathComponent("not-a-folder")
        let blocked = VocabularyBook(directory: unavailable)
        try damaged.write(to: unavailable)
        blocked.add(original, source: "Paper A")
        precondition(blocked.errorMessage != nil && blocked.entries.isEmpty)
        print("Vocabulary book checks passed.")
    }
}
