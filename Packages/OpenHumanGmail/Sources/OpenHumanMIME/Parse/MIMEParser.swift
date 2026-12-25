import Foundation
import OpenHumanCore

public enum MIMEParser {
    public static func parse(gmailPayload root: GmailPayloadPart) throws -> ParsedMessage {
        try parse(gmailPayload: root, options: .full)
    }

    public static func parse(gmailPayload root: GmailPayloadPart, options: MIMEParseOptions) throws -> ParsedMessage {
        try parse(part: root, options: options, initialWarnings: [])
    }

    public static func parse(rfc822 data: Data) throws -> ParsedMessage {
        guard data.count <= RFC822.maxInputBytes else { throw MIMEError.tooLarge(bytes: data.count) }
        guard !data.isEmpty else { throw MIMEError.malformed("empty message") }
        var state = RFC822.State()
        let root: RFC822.Part = data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            return RFC822.buildPart(bytes, 0, bytes.count, depth: 0, partID: "", state: &state)
        }
        guard !root.headers.isEmpty else { throw MIMEError.malformed("no header fields") }
        return try parse(part: root, options: .full, initialWarnings: state.warnings)
    }

    private static func parse<Node: PayloadPartNode>(part root: Node, options: MIMEParseOptions,
                                                     initialWarnings: [String]) throws -> ParsedMessage {
        var warnings: [String] = initialWarnings
        let rawHeaders = root.headerFields
        let headers = MIMEHeaders(fields: rawHeaders.map { MIMEHeaderField(name: $0.name, value: HeaderDecoder.decode($0.value)) })
        let raw = MIMEHeaders(fields: rawHeaders)

        func addresses(_ name: String) -> [EmailAddress] {
            var all: [EmailAddress] = []
            for value in raw.values(name) {
                let parsed = AddressParser.parseList(value)
                all += parsed.addresses
                warnings += parsed.warnings.map { "\(name.lowercased()): \($0)" }
            }
            return all
        }
        let from = addresses("From").first
        let date = raw["Date"].flatMap { value -> Date? in
            let parsed = MIMEDate.parse(value)
            if parsed == nil { warnings.append("date: unparseable") }
            return parsed
        }
        var body = BodyCollector(decodeAttachmentData: options.attachmentData)
        if options.body, root.hasBodyPayload || !root.childParts.isEmpty || root.attachmentIDValue != nil {
            body.walk(root, inRelated: false)
        }
        warnings += body.warnings
        return ParsedMessage(
            headers: headers,
            subject: headers["Subject"] ?? "",
            from: from, to: addresses("To"), cc: addresses("Cc"), bcc: addresses("Bcc"), replyTo: addresses("Reply-To"),
            date: date,
            messageID: raw["Message-ID"].flatMap { HeaderDecoder.messageIDs($0).first },
            inReplyTo: raw["In-Reply-To"].flatMap { HeaderDecoder.messageIDs($0).first },
            references: raw["References"].map(HeaderDecoder.messageIDs) ?? [],
            listID: headers["List-Id"], listUnsubscribe: headers["List-Unsubscribe"],
            listUnsubscribePost: headers["List-Unsubscribe-Post"],
            htmlBody: body.html, textBody: body.text,
            attachments: body.attachments, calendarParts: body.calendar, warnings: warnings,
            textFormat: body.textFormat, pendingBodyParts: body.pendingBodyParts)
    }
}

protocol PayloadPartNode {
    var partIDValue: String? { get }
    var mimeTypeValue: String? { get }
    var filenameValue: String? { get }
    var headerFields: [MIMEHeaderField] { get }
    var attachmentIDValue: String? { get }
    var declaredSize: Int? { get }
    var hasBodyPayload: Bool { get }
    var childParts: [Self] { get }
    func decodeBodyData() -> (present: Bool, data: Data?)
    func decodedBodyByteCount() -> Int?
    func decodePrefixBytes(maxBytes: Int) -> Data?
}

extension GmailPayloadPart: PayloadPartNode {
    var partIDValue: String? { partID }
    var mimeTypeValue: String? { mimeType }
    var filenameValue: String? { filename }
    var headerFields: [MIMEHeaderField] { headers }
    var attachmentIDValue: String? { attachmentID }
    var declaredSize: Int? { size }
    var hasBodyPayload: Bool { data != nil }
    var childParts: [GmailPayloadPart] { parts }

    func decodeBodyData() -> (present: Bool, data: Data?) {
        guard let encoded = data else { return (false, nil) }
        return (true, Base64URL.decode(encoded))
    }

    func decodedBodyByteCount() -> Int? {
        data.flatMap(Base64URL.decodedCount)
    }

    func decodePrefixBytes(maxBytes: Int) -> Data? {
        guard let encoded = data else { return nil }
        return BodyCollector.decodeBase64URLPrefix(encoded, maxDecodedBytes: maxBytes)
    }
}

extension RFC822.Part: PayloadPartNode {
    var partIDValue: String? { partID }
    var mimeTypeValue: String? { mimeType }
    var filenameValue: String? { filename }
    var headerFields: [MIMEHeaderField] { headers }
    var attachmentIDValue: String? { nil }
    var declaredSize: Int? { rawData?.count }
    var hasBodyPayload: Bool { rawData != nil }
    var childParts: [RFC822.Part] { parts }

    func decodeBodyData() -> (present: Bool, data: Data?) {
        guard let rawData else { return (false, nil) }
        return (true, rawData)
    }

    func decodedBodyByteCount() -> Int? {
        rawData?.count
    }

    func decodePrefixBytes(maxBytes: Int) -> Data? {
        guard let rawData else { return nil }
        return rawData.count <= maxBytes ? rawData : Data(rawData.prefix(maxBytes))
    }
}

struct BodyCollector {
    var html: String?
    var text: String?
    var textFormat: TextPartFormat = .fixed
    var attachments: [ParsedAttachment] = []
    var calendar: [String] = []
    var warnings: [String] = []
    var pendingBodyParts: [PendingBodyPart] = []

    private struct Display {
        var html: String?
        var text: String?
        var textFormat: TextPartFormat = .fixed
    }

    static let maxDepth = 64
    private static let maxWarnings = 200
    private static let angleBrackets = CharacterSet(charactersIn: "<>")
    private static let contentIDTrim = CharacterSet(charactersIn: "<> \t")
    private static let unsafeFileNameChars = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)

    private var depth = 0
    // Set once a text part has been taken as the body; a named text part after it is an attachment
    private var bodyFound = false
    private let decodeAttachmentData: Bool

    init(decodeAttachmentData: Bool) {
        self.decodeAttachmentData = decodeAttachmentData
    }

    private mutating func addWarning(_ message: String) {
        if warnings.count < Self.maxWarnings { warnings.append(message) }
    }

    mutating func walk<Node: PayloadPartNode>(_ part: Node, inRelated: Bool) {
        let display = collect(part, inRelated: inRelated)
        html = display.html
        text = display.text
        textFormat = display.text == nil ? .fixed : display.textFormat
    }

    private mutating func collect<Node: PayloadPartNode>(_ part: Node, inRelated: Bool) -> Display {
        if depth >= Self.maxDepth {
            if !warnings.contains("nesting too deep") { addWarning("nesting too deep") }
            return Display()
        }
        depth += 1
        defer { depth -= 1 }
        var cachedCT: (type: String, params: [String: String])?
        var parsedCT = false
        func resolvedContentType() -> (type: String, params: [String: String])? {
            if !parsedCT {
                cachedCT = Self.contentType(part)
                parsedCT = true
            }
            return cachedCT
        }

        let type = (part.mimeTypeValue ?? resolvedContentType()?.type ?? "text/plain").lowercased()
        if type.hasPrefix("multipart/") {
            switch type {
            case "multipart/alternative": return alternative(part)
            case "multipart/related": return related(part, contentType: resolvedContentType())
            case "multipart/signed": return part.childParts.first.map { collect($0, inRelated: inRelated) } ?? Display()
            case "multipart/encrypted":
                addWarning("encrypted message")
                encrypted(part, contentType: resolvedContentType())
                return Display()
            default: return mixed(part)
            }
        }
        let dispositionHeader = Self.header(part, "Content-Disposition")
        let dispositionLower = dispositionHeader?.lowercased() ?? ""
        let isTextBody = type == "text/html" || type == "text/plain"
        // A named text part is the body when nothing before it was, as in a single-part `text/plain; name=body.txt`
        let namedBody = part.filenameValue?.isEmpty == false && isTextBody && !bodyFound && part.hasBodyPayload
        if dispositionLower.hasPrefix("attachment") || (part.filenameValue?.isEmpty == false && !namedBody) {
            addAttachment(part, inRelated: inRelated, dispositionHeader: dispositionHeader,
                          dispositionLower: dispositionLower, contentType: resolvedContentType)
            return Display()
        }
        if isTextBody {
            let ct = resolvedContentType()
            guard let decoded = decodeText(part, contentType: ct, isHTML: type == "text/html", bodyText: true) else {
                if namedBody {
                    addAttachment(part, inRelated: inRelated, dispositionHeader: dispositionHeader,
                                  dispositionLower: dispositionLower, contentType: resolvedContentType)
                } else if let attachmentID = part.attachmentIDValue, !part.hasBodyPayload {
                    // Why: Gmail may send a large body part by attachment ID alone. The sync fetches its bytes and
                    // parses again; until then, or when that fails, it is a file to open rather than nothing.
                    pendingBodyParts.append(PendingBodyPart(partID: part.partIDValue ?? "", attachmentID: attachmentID,
                                                            mimeType: type, size: part.declaredSize,
                                                            charset: ct?.params["charset"]))
                    addAttachment(part, inRelated: false, defaultName: type == "text/html" ? "body.html" : "body.txt",
                                  dispositionHeader: dispositionHeader, dispositionLower: "",
                                  contentType: resolvedContentType)
                }
                return Display()
            }
            bodyFound = true
            // Inside a multipart, a named part shown as the body is also a file the reader may want to save
            if namedBody, depth > 1 {
                addAttachment(part, inRelated: inRelated, dispositionHeader: dispositionHeader,
                              dispositionLower: dispositionLower, contentType: resolvedContentType)
            }
            if type == "text/html" { return Display(html: decoded, text: nil) }
            return Display(html: nil, text: decoded, textFormat: Self.partTextFormat(ct))
        }
        switch type {
        case "text/calendar":
            if let ics = decodeText(part, contentType: resolvedContentType()) { calendar.append(ics) }
            addAttachment(part, inRelated: inRelated, defaultName: "invite.ics",
                          dispositionHeader: dispositionHeader, dispositionLower: dispositionLower,
                          contentType: resolvedContentType)
            return Display()
        case "message/rfc822":
            addAttachment(part, inRelated: inRelated, defaultName: "message.eml",
                          dispositionHeader: dispositionHeader, dispositionLower: dispositionLower,
                          contentType: resolvedContentType)
            return Display()
        default:
            addAttachment(part, inRelated: inRelated, dispositionHeader: dispositionHeader,
                          dispositionLower: dispositionLower, contentType: resolvedContentType)
            return Display()
        }
    }

    // RFC 1847: the first part is control information named by `protocol` (for PGP/MIME, "Version: 1"); the
    // others hold the encrypted data. They are listed as files so the user can save `encrypted.asc` and decrypt it
    // elsewhere; nothing of them is shown as the body.
    private mutating func encrypted<Node: PayloadPartNode>(_ part: Node,
                                                           contentType ct: (type: String, params: [String: String])?) {
        let control = (ct?.params["protocol"] ?? "application/pgp-encrypted").trimmingCharacters(in: .whitespaces).lowercased()
        for child in part.childParts where child.childParts.isEmpty {
            let type = (child.mimeTypeValue ?? Self.contentType(child)?.type ?? "application/octet-stream").lowercased()
            guard type != control else { continue }
            let disposition = Self.header(child, "Content-Disposition")
            addAttachment(child, inRelated: false, defaultName: "encrypted.asc", dispositionHeader: disposition,
                          dispositionLower: "", contentType: { Self.contentType(child) })
        }
    }

    private mutating func alternative<Node: PayloadPartNode>(_ part: Node) -> Display {
        var result = Display()
        var unshown: [Node] = []
        for child in part.childParts {
            if Self.isUnshownAlternative(child) {
                unshown.append(child)
                continue
            }
            let d = collect(child, inRelated: false)
            if let h = d.html { result.html = h }
            if let t = d.text {
                result.text = t
                result.textFormat = d.textFormat
            }
        }
        // With no plain or HTML version, enriched text is shown as text and any other version is listed as a file
        if result.html == nil, result.text == nil {
            for child in unshown {
                let ct = Self.contentType(child)
                let type = (child.mimeTypeValue ?? ct?.type ?? "").lowercased()
                if type == "text/enriched" || type == "text/richtext",
                   let decoded = decodeText(child, contentType: ct) {
                    bodyFound = true
                    result.text = Self.enrichedText(decoded)
                    result.textFormat = .fixed
                } else {
                    _ = collect(child, inRelated: false)
                }
            }
        }
        return Self.withoutBlankHTML(result)
    }

    // RFC 1896 enriched text as plain text: formatting commands and their parameters are dropped, `<<` is `<`, and a
    // run of n line breaks stands for n - 1 (a single one is a space) except inside `nofill`
    static func enrichedText(_ s: String) -> String {
        var out = ""
        var param = 0
        var nofill = 0
        var newlines = 0
        var chars = Array(s.replacingOccurrences(of: "\r\n", with: "\n"))[...]
        func flushNewlines() {
            if newlines > 0, param == 0 {
                out += nofill > 0 ? String(repeating: "\n", count: newlines)
                    : newlines == 1 ? " " : String(repeating: "\n", count: newlines - 1)
            }
            newlines = 0
        }
        while let c = chars.popFirst() {
            if c == "\n" {
                newlines += 1
                continue
            }
            flushNewlines()
            if c == "<", chars.first == "<" {
                chars = chars.dropFirst()
                if param == 0 { out.append("<") }
            } else if c == "<", let end = Self.enrichedCommandEnd(chars) {
                switch String(chars[..<end]).lowercased() {
                case "param": param += 1
                case "/param": param = max(0, param - 1)
                case "nofill": nofill += 1
                case "/nofill": nofill = max(0, nofill - 1)
                default: break
                }
                chars = chars[(end + 1)...]
            } else if param == 0 {
                out.append(c)
            }
        }
        if nofill > 0 || newlines > 1 { flushNewlines() }
        return out
    }

    // The `>` closing a formatting command, or nil when `<` starts no command and stays as text. RFC 1896 commands
    // are at most 60 letters, digits or hyphens after an optional `/`. Why: looking only that far keeps the
    // conversion linear when a message holds many `<` with no `>`.
    private static func enrichedCommandEnd(_ chars: ArraySlice<Character>) -> Int? {
        var index = chars.startIndex
        if index < chars.endIndex, chars[index] == "/" { index += 1 }
        let nameStart = index
        while index < chars.endIndex, index - nameStart < 60, chars[index].isASCII,
              chars[index].isLetter || chars[index].isNumber || chars[index] == "-" {
            index += 1
        }
        guard index > nameStart, index < chars.endIndex, chars[index] == ">" else { return nil }
        return index
    }

    // Versions of the body for other readers (AMP, Apple Watch, enriched text) that a choice of HTML or plain text replaces
    private static func isUnshownAlternative<Node: PayloadPartNode>(_ part: Node) -> Bool {
        guard part.childParts.isEmpty, part.filenameValue?.isEmpty != false else { return false }
        let type = (part.mimeTypeValue ?? contentType(part)?.type ?? "text/plain").lowercased()
        guard type.hasPrefix("text/"), type != "text/plain", type != "text/html", type != "text/calendar" else { return false }
        return !(header(part, "Content-Disposition")?.lowercased().hasPrefix("attachment") ?? false)
    }

    // An HTML version with nothing to see (no text, no images) must not hide a plain-text version that has text
    private static func withoutBlankHTML(_ display: Display) -> Display {
        guard let html = display.html, let text = display.text, !isBlank(text), !HTMLText.hasVisibleContent(html) else {
            return display
        }
        var result = display
        result.html = nil
        return result
    }

    private static func isBlank(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { $0.properties.isWhitespace }
    }

    private mutating func related<Node: PayloadPartNode>(_ part: Node,
                                                         contentType ct: (type: String, params: [String: String])?) -> Display {
        guard !part.childParts.isEmpty else { return Display() }
        var rootIndex = 0
        if let start = ct?.params["start"] {
            let wanted = start.trimmingCharacters(in: Self.angleBrackets)
            if let i = part.childParts.firstIndex(where: { Self.contentID($0) == wanted }) { rootIndex = i }
        }
        var result = Display()
        var firstBody: Display?
        for (i, child) in part.childParts.enumerated() {
            let d = collect(child, inRelated: true)
            if i == rootIndex {
                result = d
            } else if firstBody == nil, d.html != nil || d.text != nil {
                firstBody = d
            }
        }
        // A root without a body (an image listed first and no `start`) leaves the body to the first part that has one
        if result.html == nil, result.text == nil, let firstBody { return firstBody }
        return result
    }

    private mutating func mixed<Node: PayloadPartNode>(_ part: Node) -> Display {
        var bodies: [Display] = []
        // Per body: whether an inline attachment came between it and the body before
        var afterInlineFile: [Bool] = []
        var inlineFileSinceBody = false
        for child in part.childParts {
            let attachmentCount = attachments.count
            let d = collect(child, inRelated: false)
            if d.html != nil || d.text != nil {
                bodies.append(d)
                afterInlineFile.append(inlineFileSinceBody)
                inlineFileSinceBody = false
            } else if attachments[attachmentCount...].contains(where: \.isInline) {
                inlineFileSinceBody = true
            }
        }
        if bodies.count == 2, let pair = Self.siblingAlternative(bodies[0], bodies[1]) { return pair }
        guard var result = bodies.first else { return Display() }
        // The text bodies so far as the reader shows them (flowed text joined back into lines), for when an HTML part
        // after them turns the body into HTML
        var shownText = result.text.map { Self.logicalText($0, result.textFormat) }
        var lastWasHTML = result.html != nil
        // The text is kept only when every part gave text; otherwise readers of `text` take it from the joined HTML
        var textComplete = result.text != nil
        for (index, d) in bodies.enumerated().dropFirst() {
            if let h = d.html {
                // HTML split around an inline attachment (Apple Mail) joins without a rule; a separate part such as
                // a list footer keeps it
                let separator = lastWasHTML && afterInlineFile[index] ? "" : "<hr>"
                result.html = (result.html ?? shownText.map(Self.htmlBlock) ?? "") + separator + h
            }
            if let t = d.text {
                if result.text != nil, result.textFormat != d.textFormat { result.textFormat = .fixed }
                if result.text == nil { result.textFormat = d.textFormat }
                result.text = result.text.map { $0 + "\n\n" + t } ?? t
                let shown = Self.logicalText(t, d.textFormat)
                shownText = shownText.map { $0 + "\n\n" + shown } ?? shown
                if d.html == nil, let existing = result.html { result.html = existing + "<hr>" + Self.htmlBlock(shown) }
            } else {
                textComplete = false
            }
            lastWasHTML = d.html != nil
        }
        if !textComplete, result.html != nil {
            result.text = nil
            result.textFormat = .fixed
        }
        return result
    }

    // One plain-text and one HTML part side by side in multipart/mixed are often the same body sent twice. They are
    // read as alternatives when one is blank, or when both start with the same words and the text says little more
    // than the HTML shows.
    private static func siblingAlternative(_ a: Display, _ b: Display) -> Display? {
        let pair: (html: String, text: Display)
        if let html = a.html, a.text == nil, b.html == nil, b.text != nil {
            pair = (html, b)
        } else if let html = b.html, b.text == nil, a.html == nil, a.text != nil {
            pair = (html, a)
        } else {
            return nil
        }
        guard let text = pair.text.text else { return nil }
        let combined = Display(html: pair.html, text: text, textFormat: pair.text.textFormat)
        if isBlank(text) { return Display(html: pair.html, text: nil) }
        if !HTMLText.hasVisibleContent(pair.html) || sameContent(text: text, html: pair.html) {
            return withoutBlankHTML(combined)
        }
        return nil
    }

    private static func sameContent(text: String, html: String) -> Bool {
        let a = Array(contentSignature(text).unicodeScalars)
        let b = Array(contentSignature(HTMLText.extract(html, maxBytes: 16 * 1024)).unicodeScalars)
        guard !a.isEmpty, !b.isEmpty else { return false }
        // Why: a footer or disclaimer quoted somewhere inside the text is not the text; only a shared start counts
        let shared = min(64, a.count, b.count)
        guard shared >= 12 || a == b, a[..<shared] == b[..<shared] else { return false }
        // The HTML is the part shown, so the text must not hold much that the HTML lacks
        guard a.count <= b.count * 5 / 4 + 32 else { return false }
        // Why: parts can open alike and then diverge; the text's ending must be in the HTML too
        return contains(b, a.suffix(64))
    }

    private static func contains(_ haystack: [Unicode.Scalar], _ needle: ArraySlice<Unicode.Scalar>) -> Bool {
        guard let first = needle.first else { return true }
        guard haystack.count >= needle.count else { return false }
        for start in 0...(haystack.count - needle.count) where haystack[start] == first {
            if haystack[start..<(start + needle.count)].elementsEqual(needle) { return true }
        }
        return false
    }

    // Lowercased letters and digits only, so line breaks, markup spacing and punctuation do not matter
    private static func contentSignature(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in s.unicodeScalars.prefix(16 * 1024)
        where scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
            out.append(contentsOf: scalar.properties.lowercaseMapping.unicodeScalars)
        }
        return String(out)
    }

    private mutating func addAttachment<Node: PayloadPartNode>(
        _ part: Node,
        inRelated: Bool,
        defaultName: String? = nil,
        dispositionHeader: String?,
        dispositionLower: String,
        contentType resolvedCT: () -> (type: String, params: [String: String])?
    ) {
        let cid = Self.contentID(part)
        let inline = dispositionLower.hasPrefix("inline") || (inRelated && cid != nil)
        var name = part.filenameValue ?? ""
        if name.isEmpty {
            name = dispositionHeader.flatMap { ContentType.parse($0).params["filename"] }
                .map(HeaderDecoder.decode) ?? ""
        }
        if name.isEmpty { name = resolvedCT()?.params["name"].map(HeaderDecoder.decode) ?? "" }
        let mime = (part.mimeTypeValue ?? "application/octet-stream").lowercased()
        if name.isEmpty, mime == "message/rfc822",
           let subject = Self.embeddedSubject(part), !subject.isEmpty {
            name = Self.safeFileName(subject) + ".eml"
        }
        if name.isEmpty { name = defaultName ?? Self.reportFileNames[mime] ?? "" }
        let data = decodeAttachmentData ? part.decodeBodyData().data : nil
        let size = part.declaredSize ?? (decodeAttachmentData ? data?.count : part.decodedBodyByteCount()) ?? 0
        attachments.append(ParsedAttachment(partID: part.partIDValue ?? "", filename: name, mimeType: mime,
                                            size: size, contentID: cid, isInline: inline,
                                            gmailAttachmentID: part.attachmentIDValue, inlineData: data))
    }

    // Why: the machine-readable sections of a delivery report have no name of their own and showed as a nameless file
    private static let reportFileNames: [String: String] = [
        "message/delivery-status": "delivery-status.txt", "message/global-delivery-status": "delivery-status.txt",
        "text/rfc822-headers": "headers.txt", "message/global-headers": "headers.txt",
        "message/disposition-notification": "disposition-notification.txt",
        "message/global-disposition-notification": "disposition-notification.txt",
    ]

    private mutating func decodeText<Node: PayloadPartNode>(
        _ part: Node,
        contentType ct: (type: String, params: [String: String])?,
        isHTML: Bool = false,
        bodyText: Bool = false
    ) -> String? {
        let payload = part.decodeBodyData()
        guard payload.present else {
            // Why: the store's body repair names bodies with the first warning and downloads them again; only a plain
            // or HTML part is then read, so an invite or enriched part gets a warning the repair does not match
            if part.attachmentIDValue != nil {
                addWarning(bodyText ? "body part stored as an attachment" : "other text part sent by attachment ID")
            }
            return part.declaredSize == 0 ? "" : nil
        }
        guard let bytes = payload.data else {
            addWarning("body part is not base64url")
            return nil
        }
        var charset = ct?.params["charset"]
        // Without a MIME charset, HTML that is not UTF-8 is read in the charset its own <meta> names
        if isHTML, charset?.trimmingCharacters(in: .whitespaces).isEmpty ?? true,
           String(data: bytes, encoding: .utf8) == nil {
            charset = Self.metaCharset(bytes) ?? charset
        }
        let decoded = CharsetDecoder.decode(bytes, declaredCharset: charset)
        if let warning = decoded.warning { addWarning(warning) }
        return decoded.text
    }

    // The charset in the first `<meta charset=...>` or `<meta http-equiv content="...; charset=...">` in the first
    // 2 KB, when it is one the no-charset fallback does not already read better (see `usableMetaCharset`)
    static func metaCharset(_ data: Data) -> String? {
        let head = data.prefix(2048).map { $0 >= 0x41 && $0 <= 0x5A ? $0 | 0x20 : $0 }
        let text = String(decoding: head.map { $0 < 0x80 ? $0 : 0x3F }, as: UTF8.self)
        var searchStart = text.startIndex
        while let meta = text.range(of: "<meta", range: searchStart..<text.endIndex) {
            let tagEnd = text[meta.upperBound...].firstIndex(of: ">") ?? text.endIndex
            searchStart = tagEnd
            guard let key = text.range(of: "charset", range: meta.upperBound..<tagEnd) else { continue }
            var rest = text[key.upperBound..<tagEnd].drop(while: \.isWhitespace)
            guard rest.first == "=" else { continue }
            rest = rest.dropFirst().drop { $0.isWhitespace || $0 == "\"" || $0 == "'" }
            let name = rest.prefix { !$0.isWhitespace && !"\"';/>".contains($0) }
            guard !name.isEmpty else { continue }
            return usableMetaCharset(String(name))
        }
        return nil
    }

    // WHATWG labels for UTF-16, which a meta in ASCII-compatible bytes cannot mean; browsers read them as UTF-8
    private static let utf16Labels: Set<String> = [
        "unicode", "ucs-2", "csunicode", "iso-10646-ucs-2", "unicodefeff", "unicodefffe",
    ]
    private static let utf8Labels: Set<String> = ["unicode11utf8", "unicode20utf8", "x-unicode20utf8"]
    // Why: without a charset the part is read as UTF-8 or, when not one UTF-8 sequence is valid, windows-1252. That
    // keeps UTF-8 bodies whose template still names Latin-1, so a meta naming either is ignored.
    private static let fallbackCharsets: Set<String> = ["utf-8", "us-ascii", "windows-1252", "iso-8859-15"]
    private static let asciiProbe = "<meta http-equiv=\"Content-Type\" content='text/html; charset=x'>Az09 .,:;!?()+-"

    // A meta label worth decoding with: an ASCII-compatible encoding (the meta was readable as ASCII) that is not
    // one of the fallback charsets. UTF-7, UTF-32 and EBCDIC labels are dropped, as browsers do in a meta prescan.
    static func usableMetaCharset(_ label: String) -> String? {
        guard var name = CharsetDecoder.normalize(label) else { return nil }
        if utf16Labels.contains(name) || name.hasPrefix("utf-16") || name.hasPrefix("utf16")
            || utf8Labels.contains(name) {
            name = "utf-8"
        }
        if name == "x-user-defined" { name = "windows-1252" }
        if fallbackCharsets.contains(name) { return nil }
        if name.hasPrefix("utf") || name.hasPrefix("ucs") || name.contains("unicode") || name.contains("ebcdic") {
            return nil
        }
        guard let encoding = CharsetDecoder.encoding(for: name),
              String(data: Data(asciiProbe.utf8), encoding: encoding) == asciiProbe else { return nil }
        return name
    }

    private static func embeddedSubject<Node: PayloadPartNode>(_ part: Node) -> String? {
        guard let data = part.decodePrefixBytes(maxBytes: 64 * 1024), !data.isEmpty else {
            return nil
        }
        return data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var state = RFC822.State()
            let fields = RFC822.parseHeaders(bytes, 0, min(bytes.count, 64 * 1024), &state).fields
            return RFC822.value(fields, "Subject").map { HeaderDecoder.decode($0) }
        }
    }

    static func decodeBase64URLPrefix(_ encoded: String, maxDecodedBytes: Int) -> Data? {
        guard maxDecodedBytes > 0 else { return Data() }
        let maxChars = ((maxDecodedBytes + 2) / 3) * 4
        if encoded.utf8.count <= maxChars {
            return Base64URL.decode(encoded)
        }
        var prefix = [UInt8]()
        prefix.reserveCapacity(maxChars)
        for byte in encoded.utf8 {
            if byte == UInt8(ascii: "=") { break }
            if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0B || byte == 0x0C || byte == 0x0D {
                continue
            }
            prefix.append(byte)
            if prefix.count == maxChars { break }
        }
        return Base64URL.decode(String(decoding: prefix, as: UTF8.self))
    }

    static func safeFileName(_ s: String) -> String {
        let cleaned = String(String.UnicodeScalarView(s.unicodeScalars.map { unsafeFileNameChars.contains($0) ? "_" : $0 }.prefix(120)))
        return cleaned.trimmingCharacters(in: .whitespaces)
    }

    private static func header<Node: PayloadPartNode>(_ part: Node, _ name: String) -> String? {
        RFC822.value(part.headerFields, name)
    }

    private static func contentID<Node: PayloadPartNode>(_ part: Node) -> String? {
        header(part, "Content-ID").map { $0.trimmingCharacters(in: Self.contentIDTrim) }
    }

    private static func partTextFormat(_ ct: (type: String, params: [String: String])?) -> TextPartFormat {
        guard let params = ct?.params,
              params["format"]?.trimmingCharacters(in: .whitespaces).lowercased() == "flowed" else { return .fixed }
        return .flowed(delSp: params["delsp"]?.trimmingCharacters(in: .whitespaces).lowercased() == "yes")
    }

    private static func contentType<Node: PayloadPartNode>(_ part: Node) -> (type: String, params: [String: String])? {
        header(part, "Content-Type").map(ContentType.parse)
    }

    static func logicalText(_ text: String, _ format: TextPartFormat) -> String {
        switch format {
        case .fixed: text
        case .flowed(let delSp): FlowedText.decode(text, delSp: delSp)
        }
    }

    // A text part joined to an HTML body keeps its line breaks
    static func htmlBlock(_ text: String) -> String {
        "<div style=\"white-space:pre-wrap\">" + htmlEscape(text) + "</div>"
    }

    static func htmlEscape(_ s: String) -> String {
        guard s.utf8.contains(where: { $0 == 0x26 || $0 == 0x3C || $0 == 0x3E }) else { return s }
        var out = ""
        out.reserveCapacity(s.utf8.count + 16)
        for ch in s {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            default: out.append(ch)
            }
        }
        return out
    }
}
