import Foundation
import MailModel

public enum InlineParts {
    public static func contentID(from url: URL) -> String? {
        contentID(fromString: url.absoluteString)
    }

    // A reader URL's message scope is dropped, so a picture copied out of the reader still names its Content-ID
    public static func contentID(fromString raw: String) -> String? {
        if let part = scopedPart(fromString: raw) { return part.contentID }
        return unscopedContentID(fromString: raw)
    }

    // Why: a cid: or ohcid: URL written in an email is read whole, so its author cannot pick a message scope
    static func unscopedContentID(fromString raw: String) -> String? {
        let lower = raw.lowercased()
        let rest: Substring
        if lower.hasPrefix(URLPolicy.inlinePartScheme + ":") {
            rest = raw.dropFirst(URLPolicy.inlinePartScheme.count + 1)
        } else if lower.hasPrefix("cid:") {
            rest = raw.dropFirst(4)
        } else {
            return nil
        }
        let decoded = String(rest).removingPercentEncoding ?? String(rest)
        let id = normalize(decoded)
        return id.isEmpty ? nil : id
    }

    public static func normalize(_ contentID: String) -> String {
        var id = contentID.trimmingCharacters(in: .whitespacesAndNewlines)
        if id.hasPrefix("<"), id.hasSuffix(">"), id.count >= 2 { id = String(id.dropFirst().dropLast()) }
        return id
    }

    public static func matches(_ a: String, _ b: String) -> Bool {
        let (x, y) = (normalize(a), normalize(b))
        return x == y || x.lowercased() == y.lowercased()
    }

    // Every Content-ID a `cid:` URL in the HTML points at, normalized and lowercased. Stray "cid:" text only adds
    // an ID, so a caller that keeps referenced parts errs toward keeping one
    public static func referencedContentIDs(inHTML html: String) -> Set<String> {
        var ids = Set<String>()
        var from = html.startIndex
        while let hit = html.range(of: "cid:", options: .caseInsensitive, range: from..<html.endIndex) {
            let end = html[hit.upperBound...].firstIndex { "\"'<> )\t\r\n".contains($0) } ?? html.endIndex
            let raw = String(html[hit.upperBound..<end]).replacingOccurrences(of: "&amp;", with: "&")
            let reader = html[..<hit.lowerBound].suffix(2).lowercased() == "oh"
            if let id = contentID(fromString: (reader ? URLPolicy.inlinePartScheme + ":" : "cid:") + raw) { ids.insert(id.lowercased()) }
            from = end
        }
        return ids
    }

    public static func urlString(forContentID contentID: String) -> String {
        urlString(forContentID: contentID, scope: nil)
    }

    // The Content-ID is escaped with "/" encoded, so the first "/" of a scoped URL always ends the scope
    public static func urlString(forContentID contentID: String, scope: String?) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~@!$&'()*+,;=")
        let id = normalize(contentID)
        let escaped = id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id
        return URLPolicy.inlinePartScheme + ":" + (scope.map { $0 + "/" } ?? "") + escaped
    }

    /// The scope a reader URL carries for one message. All reader web views share one WebKit cache, and senders reuse
    /// Content-IDs (Outlook's `image001.png@...`), so without it one message could show another message's picture
    public static func scope(for message: MessageKey) -> String {
        "a\(message.account.rawValue)m\(message.rowID)"
    }

    /// The message scope and Content-ID of a reader URL made by `urlString(forContentID:scope:)`; nil for any other URL
    public static func scopedPart(fromString raw: String) -> (scope: String, contentID: String)? {
        guard raw.lowercased().hasPrefix(URLPolicy.inlinePartScheme + ":") else { return nil }
        let rest = raw.dropFirst(URLPolicy.inlinePartScheme.count + 1)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let scope = rest[..<slash]
        guard isScope(scope) else { return nil }
        let escaped = String(rest[rest.index(after: slash)...])
        let id = normalize(escaped.removingPercentEncoding ?? escaped)
        return id.isEmpty ? nil : (String(scope), id)
    }

    // Why: only the exact shape `scope(for:)` makes counts, so a Content-ID that holds "/" is not read as a scope
    static func isScope(_ s: Substring) -> Bool {
        var u = Array(s.utf8)[...]
        func digits() -> Bool {
            if u.first == 45 { u = u.dropFirst() }
            let count = u.prefix { $0 >= 48 && $0 <= 57 }.count
            u = u.dropFirst(count)
            return count > 0
        }
        guard u.first == 97 else { return false }
        u = u.dropFirst()
        guard digits(), u.first == 109 else { return false }
        u = u.dropFirst()
        return digits() && u.isEmpty
    }
}
