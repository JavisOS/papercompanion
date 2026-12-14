@main
struct CheckVocabularyLegacy {
    static func main() {
        let recover = VocabularyLegacy.coveredSentences
        let short = [1: ["a", "b", "c"], 2: ["d"], 3: ["e", "f"]]
        precondition(recover(short, 3, []).isEmpty)
        precondition(recover(short, 3, [1]) == ["b", "c", "d", "f"])
        precondition(recover(short, 3, [2]) == ["a", "d", "e"])
        precondition(recover(short, 3, [1, 2]) == recover(short, 3, [0]))

        // Missing rounds must stay missing. On the second pass slides rotate by page parity.
        let slides = Dictionary(uniqueKeysWithValues: (1...25).map { ($0, [String($0)]) })
        let first = [1, 3, 5, 7, 9, 11, 14, 16, 18, 20, 22, 25]
        let second = [2, 6, 10, 13, 17, 21, 24]
        let third = [4, 8, 12, 15, 19, 23]
        precondition(recover(slides, 25, [0, 2]) == Set((first + third).map(String.init)))
        precondition(recover(slides, 25, [1]) == Set(second.map(String.init)))
        precondition(recover(slides, 25, [4]) == ["6", "13", "21"])
        precondition(recover(slides, 25, [4, 7]) == recover(slides, 25, [1]))
        let sparse = [1: ["first"], 2: []]
        precondition(recover(sparse, 49, [1]).isEmpty)
        precondition(recover(sparse, 49, [3]) == ["first"])

        // One short page leaves enough of the budget to fit three 335-character
        // sentences on each remaining page. Include the exact newline cost.
        let shortPage = String(repeating: "a", count: 120)
        var dense = [1: [shortPage]]
        for page in 2...12 {
            dense[page] = (0..<8).map { row in
                let label = "Page \(page), row \(row)."
                return label + String(repeating: "b", count: 335 - label.count)
            }
        }
        let partial = recover(dense, 12, [0, 2, 3])
        precondition(partial.count == 56 && partial.contains(shortPage))
        for page in 2...12 {
            for (row, sentence) in dense[page]!.enumerated() {
                precondition(partial.contains(sentence) == !(3...5).contains(row))
            }
        }
        precondition(recover(dense, 12, Array(0..<1000)).count == 89)
        print("Vocabulary legacy checks passed.")
    }
}
