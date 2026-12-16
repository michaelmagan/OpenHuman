import Foundation

public enum InlineParts {
    public static func contentID(from url: URL) -> String? {
        contentID(fromString: url.absoluteString)
    }

    public static func contentID(fromString raw: String) -> String? {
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
            if let id = contentID(fromString: "cid:" + raw) { ids.insert(id.lowercased()) }
            from = end
        }
        return ids
    }

    public static func urlString(forContentID contentID: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~@!$&'()*+,;=")
        let id = normalize(contentID)
        return URLPolicy.inlinePartScheme + ":" + (id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id)
    }
}
