import Foundation

enum VocabularyLevel: String, CaseIterable, Codable {
    case foundation, academic, research

    var title: String {
        switch self {
        case .foundation: "基础阅读"
        case .academic: "学术进阶"
        case .research: "科研精读"
        }
    }

    var detail: String {
        switch self {
        case .foundation: "刚开始读英文论文，积累常见学术词。"
        case .academic: "能读懂大意，练习论证、比较和描述方法。"
        case .research: "已熟悉学术英语，重点学精确用词、熟词生义和领域术语。"
        }
    }

    fileprivate var instruction: String {
        switch self {
        case .foundation:
            "Reader: new to papers. Include core academic vocabulary and common research verbs. Skip everyday English."
        case .academic:
            "Reader: comfortable with general English. Skip elementary academic words. Focus on academic senses, argument, comparison, methods and limitations."
        case .research:
            """
            Reader: experienced researcher with strong academic English. Assume standard paper vocabulary and common
            field basics are known. Be selective: precise verbs, nuanced modifiers, less obvious technical senses
            and established specialist vocabulary valuable for reading or writing other papers in this field.
            """
        }
    }
}

enum VocabularyFocus: String, CaseIterable, Codable {
    case balanced, wordsOnly, phrasesOnly

    var title: String {
        switch self {
        case .balanced: "单词与搭配"
        case .wordsOnly: "只选单词"
        case .phrasesOnly: "只选短语"
        }
    }
}

struct VocabularyCriteria: Codable, Equatable {
    var level: VocabularyLevel = .research
    var focus: VocabularyFocus = .balanced

    var title: String { "\(level.title) · \(focus.title)" }

    var instructions: String {
        var rules = """
            \(level.instruction)
            Apply a transfer test: would learning this help with several unrelated papers in the same field?
            Reject author-defined labels, names, citations, formula fragments and strings tied to this experiment.
            Never pad the list. Copy only complete, contiguous terms present on the given page, in their original form.
            """
        if focus != .phrasesOnly {
            rules += """

            Make an independent pass over every sentence for SINGLE words: verbs, adjectives, adverbs and nouns.
            Extract valuable individual words even when embedded in longer expressions. Give the word's own meaning.
            Hyphenated lexical compounds count as one word.
            """
        }
        if focus == .wordsOnly {
            return rules + "\nReturn single words only. No spaces in term. Do not return phrases."
        }
        if focus == .balanced {
            rules += """

            Independently look for reusable expressions. Check that neither individual words nor expressions were
            overlooked. Combine both sets by transfer value, without any quota or preference for either kind.
            """
        } else {
            rules += "\nReturn only multiword expressions. No single words."
        }
        return rules + """

            Keep the smallest conventional collocation, idiom, academic writing pattern or established field term.
            Include the full names of useful acronyms explicitly defined here. Put only the full form as printed
            in "term", without the parenthesized abbreviation. Never guess an expansion. Usually 2-4 words,
            up to 10 if the complete name or fixed expression requires it. Reject arbitrary noun groups,
            transparent combinations such as 'model size', ad hoc clauses, variables and attached arguments.
            For each expression add "use": a short Chinese note (up to 20 characters) describing WHERE to reuse it,
            not a second translation or a claim about frequency. If no specific use comes to mind, omit it.
            """
    }

    // The model judges meaning and difficulty. Recheck observable features locally,
    // including for older rounds. Keep all verified results accessible in the archive.
    func curated(_ items: [VocabularyTerm]) -> [VocabularyTerm] {
        items.filter { item in
            if item.isSingleWord {
                return focus != .phrasesOnly && acceptsWord(item.term)
            }
            return focus != .wordsOnly && acceptsPhrase(item)
        }
    }

    private func acceptsWord(_ term: String) -> Bool {
        let word = term.lowercased()
        guard word.count > 1, word.contains(where: \.isLetter), !Self.functionWords.contains(word),
              !word.hasSuffix("'s"), !word.contains(where: \.isNumber) else { return false }
        if level != .foundation && Self.everyday.contains(word) { return false }
        return level != .research || !Self.basicAcademic.contains(word)
    }

    private func acceptsPhrase(_ item: VocabularyTerm) -> Bool {
        let term = item.term.lowercased()
        if item.abbreviation != nil || Self.commonPatterns.contains(term) { return true }
        let parts = term.components(separatedBy: " ")
        guard (2...(item.use == nil ? 4 : 10)).contains(parts.count), !term.contains("'"), !term.contains(where: \.isNumber),
              !parts.contains(where: { ($0.count < 2 && $0 != "a") || Self.clauseMarkers.contains($0) }),
              !["a", "an", "the", "no"].contains(parts[0]), !["a", "an", "the"].contains(parts.last!) else {
            return false
        }
        // A prepositional tail often describes the particular experiment rather
        // than the reusable expression. Keep fixed frames and verified full names.
        if parts.count > 4 && !Self.connectors.contains(parts[0]) &&
            !Self.connectors.contains(parts.last!) { return false }
        if level == .foundation { return true }
        let tokens = VocabularyBook.key(term).components(separatedBy: " ")
        if tokens.allSatisfy({ Self.everyday.contains($0) || Self.basicAcademic.contains($0) }) { return false }
        // Older models often return whole pieces of sentences without a usage note.
        // Keep recognizable academic constructions and otherwise prefer precision.
        if item.use != nil { return true }
        if level == .academic { return parts.count == 2 || Self.connectors.contains(parts.last!) }
        return Self.connectors.contains(parts.last!) || Self.technicalHeads.contains(parts.last!)
            || (parts.count == 2 && parts.last!.contains("-"))
    }

    private static let clauseMarkers: Set<String> = [
        "i", "we", "you", "he", "she", "it", "they", "our", "their", "this", "these", "those", "that",
        "whether", "which", "who", "when", "where", "because", "if", "is", "are", "was", "were", "can", "cannot"
    ]
    private static let functionWords = clauseMarkers.union([
        "the", "an", "and", "or", "of", "in", "by", "on", "as", "to", "from", "with", "for", "not", "but",
        "at", "so", "be", "has", "have", "will", "would", "could", "should", "may", "than", "then", "also"
    ])
    private static let everyday: Set<String> = [
        "good", "bad", "new", "old", "high", "low", "small", "large", "first", "last", "early", "late",
        "long", "short", "more", "less", "many", "different", "same", "other", "one", "two", "three",
        "number", "time", "size", "length", "count", "counts", "next", "step", "steps", "multi", "history",
        "author", "authors", "text", "word", "words", "use", "uses", "used", "make", "find", "show", "shows"
    ]
    private static let basicAcademic: Set<String> = [
        "model", "models", "data", "dataset", "datasets", "training", "test", "testing", "sample", "samples",
        "task", "tasks", "error", "errors", "rate", "rates", "problem", "problems", "difficulty", "input", "output",
        "paper", "study", "method", "methods", "result", "results", "table", "figure", "analysis", "example",
        "experiment", "experiments", "performance", "accuracy", "approach", "language", "based", "using",
        "increase", "decrease", "improve", "important", "significant", "average", "fixed", "train", "trained"
    ]
    private static let connectors: Set<String> = [
        "to", "from", "with", "by", "of", "on", "at", "for", "into", "under", "against", "out", "over", "in"
    ]
    private static let technicalHeads: Set<String> = [
        "inference", "variance", "bias", "regularization", "estimation", "optimization", "likelihood",
        "entropy", "gradient", "equilibrium", "sampling", "interval", "bound", "ratio", "divergence"
    ]
    private static let commonPatterns: Set<String> = [
        "account for", "rule out", "give rise to", "in light of", "by virtue of", "at odds with", "consistent with",
        "in contrast to", "in the absence of", "on par with", "subject to", "under the assumption", "robust to",
        "latent variable", "selection bias", "confidence interval", "odds ratio", "binomial variance", "post hoc",
        "it is worth noting that", "to the best of our knowledge", "as a rule of thumb", "on the other hand"
    ]
}
