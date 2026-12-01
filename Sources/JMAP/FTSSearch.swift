/// Full-text search over the `emails_fts` FTS5 table (schema v3).
///
/// Semantics differ deliberately from the old `LIKE %term%` substring
/// search, which FTS5 cannot express: the filter text is split into
/// words, and a message matches when every word is a *prefix* of some
/// word in its indexed text. So `report` matches "Quarterly report",
/// `rep` matches it too, but `eport` (a mid-word substring) does not,
/// and `100%` matches "Pizza 100%" because `100` is a word. Words are
/// runs of alphanumeric characters, lowercased; anything else is a
/// separator. A filter with no words matches nothing — an empty MATCH is
/// a syntax error in FTS5, so no MATCH clause is emitted at all.
///
/// Both the SQL (`filterSQL`) and the Swift mirror (`emailMatchesFilter`)
/// use this, so they cannot drift apart. The mirror tokenizes the same
/// way; it agrees with FTS5's unicode61 tokenizer on ordinary text, but
/// exotic token boundaries (combining marks, some scripts) can differ —
/// the tests pin the cases that matter.
enum FTSSearch {
    /// The words in `text`: runs of alphanumeric Unicode scalars, lowercased.
    /// Uses Unicode general categories (letters and numbers), the same
    /// classes FTS5's unicode61 tokenizer treats as word characters —
    /// `CharacterSet` is Foundation, which this module does not use.
    static func words(_ text: String) -> [String] {
        func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter,
                 .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber:
                return true
            default:
                return false
            }
        }
        var words: [String] = []
        var current = ""
        for scalar in text.unicodeScalars {
            if isWordScalar(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                words.append(current.lowercased())
                current = ""
            }
        }
        if !current.isEmpty { words.append(current.lowercased()) }
        return words
    }

    /// An FTS5 MATCH expression for `text`, or nil when it has no words.
    /// Each word becomes a prefix term; terms are ANDed.
    static func matchExpression(_ text: String) -> String? {
        let terms = words(text)
        guard !terms.isEmpty else { return nil }
        return terms.map { "\($0)*" }.joined(separator: " AND ")
    }

    /// Whether `searchText` (the lowercased combined index text) matches
    /// `query` under the same rule the SQL MATCH implements.
    static func matches(searchText: String, query: String) -> Bool {
        let terms = words(query)
        guard !terms.isEmpty else { return false }
        let haystack = words(searchText)
        return terms.allSatisfy { term in haystack.contains { $0.hasPrefix(term) } }
    }

    /// The words of every `text`/`body` condition in `filter` that is not
    /// under a NOT — the terms a relevance ranking should reward. Terms
    /// under NOT are excluded: matching one removes the message from the
    /// result, so it cannot make it more relevant.
    static func rankingWords(_ filter: JSON?) -> [String] {
        guard let filter, !filter.isNull else { return [] }
        if let conditions = filter["conditions"]?.array {
            if filter["operator"]?.string == "NOT" { return [] }
            return conditions.flatMap { rankingWords($0) }
        }
        guard let condition = filter.object else { return [] }
        var words: [String] = []
        for (key, value) in condition where key == "text" || key == "body" {
            if let text = value.string { words += self.words(text) }
        }
        return words
    }

    /// A MATCH expression over the ranking words, or nil when there are none.
    static func rankingExpression(_ filter: JSON?) -> String? {
        let terms = rankingWords(filter)
        guard !terms.isEmpty else { return nil }
        return terms.map { "\($0)*" }.joined(separator: " AND ")
    }
}
