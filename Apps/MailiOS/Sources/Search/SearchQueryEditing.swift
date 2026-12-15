import Foundation
import MailFeatures

/// Edits to the text of a search query that the phone's chips and scope pills make. They work on the same
/// tokens the search model parses, so what a pill adds is what the field shows.
enum SearchQueryEditing {
    static func quoted(_ value: String) -> String {
        value.contains(where: \.isWhitespace) ? "\"" + value + "\"" : value
    }

    static func removing(_ token: SearchToken, from text: String) -> String {
        var result = text
        result.removeSubrange(token.range)
        return tidy(result)
    }

    static func isOn(_ op: SearchOperator, _ value: String, in text: String) -> Bool {
        SearchSyntax.tokens(text).contains { matches($0, op, value) }
    }

    /// Adds `op:value`, or removes it when it is already in the query. An exclusive operator (`in:`) replaces
    /// another token of the same operator.
    static func toggling(_ op: SearchOperator, _ value: String, in text: String, exclusive: Bool = false) -> String {
        let tokens = SearchSyntax.tokens(text)
        if let same = tokens.first(where: { matches($0, op, value) }) { return removing(same, from: text) }
        var result = text
        if exclusive {
            for token in tokens.reversed() where token.operator == op && !token.isNegated {
                result.removeSubrange(token.range)
            }
            result = tidy(result)
        }
        let word = op.rawValue + ":" + quoted(value)
        return result.isEmpty ? word + " " : result + " " + word + " "
    }

    private static func matches(_ token: SearchToken, _ op: SearchOperator, _ value: String) -> Bool {
        token.operator == op && !token.isNegated && token.value.caseInsensitiveCompare(value) == .orderedSame
    }

    private static func tidy(_ text: String) -> String {
        let words = text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return "" }
        let joined = words.joined(separator: " ")
        return text.last?.isWhitespace == true ? joined + " " : joined
    }
}

/// A fixed scope pill: one operator and value.
struct SearchScope: Identifiable, Hashable {
    let title: String
    let symbol: String
    let op: SearchOperator
    let value: String
    var exclusive = false

    var id: String { op.rawValue + ":" + value }

    static let all: [SearchScope] = [
        SearchScope(title: "Inbox", symbol: "tray", op: .in, value: "inbox", exclusive: true),
        SearchScope(title: "Sent", symbol: "paperplane", op: .in, value: "sent", exclusive: true),
        SearchScope(title: "Unread", symbol: "circle.fill", op: .is, value: "unread"),
        SearchScope(title: "Starred", symbol: "star", op: .is, value: "starred"),
        SearchScope(title: "Attachments", symbol: "paperclip", op: .has, value: "attachment"),
    ]
}
