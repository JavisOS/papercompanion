/// Reconstruct 2.6.x requests locally, only for the same PDF content digest.
/// Page numbers start at 1. Whole-document rounds start at 0 and keep gaps for truncated replies.
enum VocabularyLegacy {
    static func coveredSentences(pages: [Int: [String]], pageCount: Int, completedRounds: [Int]) -> Set<String> {
        guard pageCount > 0, !pages.isEmpty, !completedRounds.isEmpty else { return [] }
        let groups = 1 + (pageCount - 1) / 12
        // Invert the old sampler: 12 evenly spaced pages first, then interleave the rest by rank.
        let anchors = (0..<12).map { 1 + $0 * (pageCount - 1) / 11 }
        let numbers = pages.keys.filter { (1...pageCount).contains($0) && pages[$0]?.isEmpty == false }
        let buckets = Dictionary(grouping: numbers) { page in
            guard groups > 1, !anchors.contains(page) else { return 0 }
            let rank = page - 1 - anchors.prefix(while: { $0 < page }).count
            return 1 + rank % (groups - 1)
        }
        // The old sampler tried at most two more groups if the first contained no prose.
        var passes: [Int: Set<Int>] = [:]
        for round in completedRounds where round >= 0 {
            for offset in 0..<min(groups, 3) {
                let bucket = (round % groups + offset) % groups
                guard buckets[bucket] != nil else { continue }
                passes[bucket, default: []].insert(round / groups)
                break
            }
        }

        // Partition each page only once, even if the user revisited it many times.
        var covered = Set<String>()
        for (bucket, visits) in passes {
            guard let group = buckets[bucket] else { continue }
            let parity = Set(visits.map { $0 % 2 })
            if group.count > 1, group.allSatisfy({ pages[$0]?.count == 1 }) {
                for (i, page) in group.sorted().enumerated() where visits.contains(0) || parity.contains(i % 2) {
                    covered.formUnion(pages[page]!)
                }
                continue
            }
            let sizes = group.map { page in (pages[page]!.reduce(-1) { $0 + 1 + $1.count }, page) }
            var remaining = 12_000
            for (i, item) in sizes.sorted(by: <).enumerated() {
                let (size, page) = item
                let sentences = pages[page]!
                let quota = min(size, remaining / (group.count - i))
                remaining -= quota
                if size <= quota {
                    if visits.contains(0) || sentences.count == 1 || parity.count == 2 {
                        covered.formUnion(sentences)
                    } else {
                        let middle = sentences.count / 2
                        covered.formUnion(parity.contains(0) ? sentences[..<middle] : sentences[middle...])
                    }
                    continue
                }
                var chunks: [[String]] = [[]]
                var length = -1
                for sentence in sentences {
                    if length >= 0 && length + 1 + sentence.count > quota {
                        chunks.append([])
                        length = -1
                    }
                    chunks[chunks.count - 1].append(sentence)
                    length += 1 + sentence.count
                }
                for index in Set(visits.map({ $0 % chunks.count })) {
                    covered.formUnion(chunks[index])
                }
            }
        }
        return covered
    }
}
