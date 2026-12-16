import Foundation

public enum MailLinkParser {
    public static func parse(_ url: URL) -> Result<MailLink, MailLinkError> {
        parse(string: url.absoluteString)
    }

    public static func parse(string: String) -> Result<MailLink, MailLinkError> {
        do { return .success(try parseThrowing(string)) } catch let e as MailLinkError { return .failure(e) } catch {
            return .failure(.invalidEncoding)
        }
    }

    private static func parseThrowing(_ string: String) throws -> MailLink {
        guard string.utf8.count <= LinkGrammar.maxURLBytes else { throw MailLinkError.tooLong }
        guard let comps = URLComponents(string: string) else { throw MailLinkError.invalidEncoding }
        guard comps.scheme?.lowercased() == LinkGrammar.scheme else { throw MailLinkError.wrongScheme }
        guard comps.percentEncodedUser == nil, comps.percentEncodedPassword == nil, comps.port == nil,
              comps.fragment == nil
        else { throw MailLinkError.invalidEncoding }
        guard let host = comps.percentEncodedHost?.lowercased(), !host.isEmpty else { throw MailLinkError.unknownRoute }
        let segments = try pathSegments(comps.percentEncodedPath)
        let query = try queryItems(comps.percentEncodedQuery)

        switch host {
        case "thread", "draft":
            guard segments.count == 2 else { throw MailLinkError.unknownRoute }
            let account = try accountRef(segments[0])
            let id = try validatedID(segments[1])
            return host == "thread" ? .thread(account: account, threadID: id) : .draft(account: account, draftID: id)

        case "review":
            guard segments.isEmpty else { throw MailLinkError.unknownRoute }
            let defaultAccount = try query["account"].map(accountRef)
            guard let idsText = query["ids"], !idsText.isEmpty else { throw MailLinkError.invalidID }
            let items = idsText.split(separator: ",", maxSplits: LinkGrammar.maxReviewIDs, omittingEmptySubsequences: false)
            guard items.count <= LinkGrammar.maxReviewIDs else { throw MailLinkError.tooManyItems }
            let refs: [DraftRef] = try items.map { item in
                if let colon = item.firstIndex(of: ":") {
                    let account = try accountRef(String(item[..<colon]))
                    return DraftRef(account: account, draftID: try validatedID(String(item[item.index(after: colon)...])))
                }
                guard let account = defaultAccount else { throw MailLinkError.invalidID }
                return DraftRef(account: account, draftID: try validatedID(String(item)))
            }
            return .review(refs)

        case "search":
            guard segments.isEmpty else { throw MailLinkError.unknownRoute }
            let account = try query["account"].map(accountRef)
            return .search(query: query["q"] ?? "", account: account)

        case "compose":
            guard segments.isEmpty else { throw MailLinkError.unknownRoute }
            let account = try query["account"].map(accountRef)
            let to = try addresses(query["to"], limit: LinkGrammar.maxRecipients)
            let cc = try addresses(query["cc"], limit: LinkGrammar.maxRecipients - to.count)
            let subject = query["subject"].map { singleLine(stripControls($0)) }
            if let s = subject, s.count > LinkGrammar.maxSubjectCharacters { throw MailLinkError.tooLong }
            let body = query["body"].map(stripControls)
            if let b = body, b.utf8.count > LinkGrammar.maxBodyBytes { throw MailLinkError.tooLong }
            return .compose(ComposePrefill(account: account, to: to, cc: cc, subject: subject, body: body,
                                           droppedBcc: query.keys.contains("bcc")))

        case "settings":
            guard query.isEmpty else { throw MailLinkError.unknownRoute }
            switch segments.count {
            case 1:
                return .settings(.page(try settingsID(segments[0])))
            case 2 where segments == ["ai", "prompts"]:
                return .settings(.aiPrompts(promptID: nil))
            case 3 where segments[0] == "ai" && segments[1] == "prompts":
                return .settings(.aiPrompts(promptID: try settingsID(segments[2])))
            default:
                throw MailLinkError.unknownRoute
            }

        default:
            throw MailLinkError.unknownRoute
        }
    }

    private static func isASCIILetter(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
            || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
    }

    private static func isASCIIDigit(_ byte: UInt8) -> Bool {
        byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
    }

    private static func isForbiddenAddressASCII(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "<"), UInt8(ascii: ">"), UInt8(ascii: "("), UInt8(ascii: ")"),
             UInt8(ascii: "["), UInt8(ascii: "]"), UInt8(ascii: ","), UInt8(ascii: ";"),
             UInt8(ascii: ":"), UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: " "):
            return true
        default:
            return false
        }
    }

    static func settingsID(_ raw: String) throws -> String {
        let utf8 = raw.utf8
        guard (1...64).contains(utf8.count) else { throw MailLinkError.invalidID }
        var hasLetter = false
        for byte in utf8 {
            if isASCIILetter(byte) {
                hasLetter = true
            } else if !isASCIIDigit(byte), byte != UInt8(ascii: "."),
                      byte != UInt8(ascii: "_"), byte != UInt8(ascii: "-") {
                throw MailLinkError.invalidID
            }
        }
        guard hasLetter else { throw MailLinkError.invalidID }
        return raw
    }

    private static func decode(_ s: Substring) throws -> String {
        guard s.utf8.contains(UInt8(ascii: "%")) else { return String(s) }
        guard let d = String(s).removingPercentEncoding else { throw MailLinkError.invalidEncoding }
        return d
    }

    private static func pathSegments(_ path: String) throws -> [String] {
        if path.isEmpty || path == "/" { return [] }
        guard path.hasPrefix("/") else { throw MailLinkError.unknownRoute }
        return try path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(decode)
    }

    private static func queryItems(_ query: String?) throws -> [String: String] {
        guard let query, !query.isEmpty else { return [:] }
        var result: [String: String] = [:]
        for pair in query.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = try decode(parts[0]).lowercased()
            let value = parts.count > 1 ? try decode(parts[1]) : ""
            if result[name] == nil { result[name] = value }
        }
        return result
    }

    static func accountRef(_ raw: String) throws -> AccountRef {
        let utf8 = raw.utf8
        guard (1...254).contains(utf8.count) else { throw MailLinkError.invalidID }
        var hasAlnum = false
        for byte in utf8 {
            if isASCIILetter(byte) || isASCIIDigit(byte) {
                hasAlnum = true
            } else if byte != UInt8(ascii: "."), byte != UInt8(ascii: "_"),
                      byte != UInt8(ascii: "+"), byte != UInt8(ascii: "@"),
                      byte != UInt8(ascii: "-") {
                throw MailLinkError.invalidID
            }
        }
        guard hasAlnum else { throw MailLinkError.invalidID }
        return AccountRef(raw)
    }

    static func validatedID(_ raw: String) throws -> String {
        let utf8 = raw.utf8
        guard (1...64).contains(utf8.count) else { throw MailLinkError.invalidID }
        for byte in utf8 {
            if !isASCIILetter(byte), !isASCIIDigit(byte),
               byte != UInt8(ascii: "_"), byte != UInt8(ascii: "-") {
                throw MailLinkError.invalidID
            }
        }
        return raw
    }

    private static func addresses(_ value: String?, limit: Int) throws -> [String] {
        guard let value, !value.isEmpty else { return [] }
        var out: [String] = []
        for part in value.split(separator: ",") {
            let a = part.trimmingCharacters(in: .whitespaces)
            if a.isEmpty { continue }
            guard out.count < limit else { throw MailLinkError.tooManyItems }
            guard isPlausibleAddress(a) else { throw MailLinkError.invalidAddress }
            out.append(a)
        }
        return out
    }

    static func isPlausibleAddress(_ a: String) -> Bool {
        guard a.utf8.count <= 254 else { return false }
        var sawAt = false
        var localCount = 0
        var domainCount = 0
        var hasDot = false
        var prevWasDot = false
        for scalar in a.unicodeScalars {
            let value = scalar.value
            if value < 0x80 {
                if value < 0x20 || value == 0x7F || isForbiddenAddressASCII(UInt8(value)) { return false }
                if value == UInt32(UInt8(ascii: "@")) {
                    if sawAt || localCount == 0 { return false }
                    sawAt = true
                    continue
                }
                if sawAt {
                    let isDot = value == UInt32(UInt8(ascii: "."))
                    if isDot {
                        if domainCount == 0 || prevWasDot { return false }
                        hasDot = true
                    }
                    prevWasDot = isDot
                    domainCount += 1
                } else {
                    localCount += 1
                }
            } else {
                if isControl(scalar) { return false }
                if sawAt {
                    prevWasDot = false
                    domainCount += 1
                } else {
                    localCount += 1
                }
            }
        }
        return sawAt && hasDot && !prevWasDot
    }

    private static func isControl(_ s: Unicode.Scalar) -> Bool {
        if s.value < 0x80 { return s.value < 0x20 || s.value == 0x7F }
        return s.properties.generalCategory == .control
    }

    static func stripControls(_ text: String) -> String {
        let needsStrip = text.unicodeScalars.contains { $0 != "\n" && $0 != "\t" && isControl($0) }
        guard needsStrip else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { $0 == "\n" || $0 == "\t" || !isControl($0) }))
    }

    // Why: a subject is one header line; a line break from a link would leave a message that cannot be sent
    static func singleLine(_ text: String) -> String {
        guard text.contains(where: { $0.isNewline || $0 == "\t" }) else { return text }
        return text.split(whereSeparator: { $0.isNewline || $0 == "\t" }).joined(separator: " ")
    }
}
