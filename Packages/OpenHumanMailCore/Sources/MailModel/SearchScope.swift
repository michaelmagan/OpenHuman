/// Whether a search query opens Trash or Spam. A search leaves out messages in Trash and Spam unless the query names
/// them with `in:trash`, `in:spam` or `in:anywhere`, so a listed conversation can hide such messages.
public struct SearchScope: Hashable, Sendable {
    public var trash = false
    public var spam = false

    /// Reads the query as the search parser does: words break at spaces, quotes and brackets, a quoted phrase is
    /// text, and a leading `-` negates a word or a bracketed group. When in doubt it reports the place as closed.
    public init(_ query: String) {
        var trash = false, spam = false
        var negatedGroups: [Bool] = []
        var negateNext = false
        var word = ""
        var inPhrase = false
        func finishWord() {
            defer { word = ""; negateNext = false }
            guard !word.isEmpty, !negateNext, !negatedGroups.contains(true) else { return }
            let parts = word.lowercased().split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0] == "in" else { return }
            switch parts[1] {
            case "anywhere": trash = true; spam = true
            case "trash": trash = true
            case "spam": spam = true
            default: break
            }
        }
        for character in query {
            if inPhrase {
                if character == "\"" { inPhrase = false; negateNext = false }
                continue
            }
            switch character {
            case "\"":
                finishWord()
                inPhrase = true
            case "(", "{":
                let negated = negateNext && word.isEmpty
                finishWord()
                negatedGroups.append(negated)
            case ")", "}":
                finishWord()
                if !negatedGroups.isEmpty { negatedGroups.removeLast() }
            case "-" where word.isEmpty:
                negateNext = true
            default:
                if character.isWhitespace { finishWord() } else { word.append(character) }
            }
        }
        finishWord()
        self.trash = trash
        self.spam = spam
    }
}
