import Foundation
import OpenHumanCore
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

extension OutgoingMessage {
    public func removingAgentMarkers() -> OutgoingMessage {
        var copy = self
        copy.extraHeaders = extraHeaders.filter { !$0.name.lowercased().hasPrefix("x-openhuman-") }
        return copy
    }
}

public enum MIMEBuilder {
    static let maxBytes = 35 * 1024 * 1024
    // Why: an extra header with one of these names would bypass the builder's rules (e.g. Bcc)
    static let reservedHeaders: Set<String> = [
        "from", "to", "cc", "bcc", "resent-bcc", "reply-to", "subject", "date", "message-id", "in-reply-to", "references",
        "mime-version", "content-type", "content-transfer-encoding", "content-disposition", "content-id",
    ]
    private static let hexLower: [UInt8] = Array("0123456789abcdef".utf8)
    private static let mimeTokenChars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$&^_.+-"
    )
    private static let contentIDTrimChars = CharacterSet(charactersIn: "<> ")
    private static let headerNameChars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-"
    )
    private static let forbiddenAddressChars = CharacterSet(charactersIn: "<>,;\"()\\")
        .union(.whitespaces)
        .union(.controlCharacters)
    private static let weekdayNames = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
    private static let monthNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    private static let fallbackDateFormatter: Mutex<DateFormatter> = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss '+0000'"
        return Mutex(f)
    }()

    public static func build(_ message: OutgoingMessage, bcc: BccHandling) throws -> Data {
        try build(message, bcc: bcc, boundary: { randomBoundary() })
    }

    static func randomBoundary() -> String {
        var rng = SystemRandomNumberGenerator()
        var out = [UInt8]()
        out.reserveCapacity(35)
        out.append(UInt8(ascii: "o"))
        out.append(UInt8(ascii: "h"))
        out.append(UInt8(ascii: "-"))
        for _ in 0..<2 {
            var word = rng.next()
            for _ in 0..<8 {
                let byte = UInt8(truncatingIfNeeded: word)
                out.append(hexLower[Int(byte >> 4)])
                out.append(hexLower[Int(byte & 0x0F)])
                word >>= 8
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private indirect enum Node {
        case leaf(headers: [String], body: String, isBase64Body: Bool)
        case multipart(subtype: String, children: [Node])
    }

    private indirect enum RenderedNode {
        case leaf(headers: [String], body: String)
        case multipart(subtype: String, boundary: String, children: [RenderedNode])

        var headers: [String] {
            switch self {
            case .leaf(let h, _): return h
            case .multipart(let subtype, let boundary, _):
                return ["Content-Type: multipart/\(subtype); boundary=\"\(boundary)\""]
            }
        }

        func bodyByteCount() -> Int {
            switch self {
            case .leaf(_, let body):
                return body.utf8.count
            case .multipart(_, let boundary, let children):
                let bLen = boundary.utf8.count
                var total = 2 + bLen + 4 // "--\(boundary)--\r\n"
                for child in children {
                    total += 2 + bLen + 2 // "--\(boundary)\r\n"
                    let h = child.headers
                    for (idx, line) in h.enumerated() {
                        total += line.utf8.count + (idx + 1 < h.count ? 2 : 0)
                    }
                    total += 4 + child.bodyByteCount() + 2 // "\r\n\r\n" + body + "\r\n"
                }
                return total
            }
        }

        func appendBody(to data: inout Data) {
            switch self {
            case .leaf(_, let body):
                data.append(contentsOf: body.utf8)
            case .multipart(_, let boundary, let children):
                let crlf: [UInt8] = [0x0D, 0x0A]
                let dashes: [UInt8] = [0x2D, 0x2D]
                let bUTF8 = boundary.utf8
                for child in children {
                    data.append(contentsOf: dashes)
                    data.append(contentsOf: bUTF8)
                    data.append(contentsOf: crlf)
                    let h = child.headers
                    for (idx, line) in h.enumerated() {
                        data.append(contentsOf: line.utf8)
                        if idx + 1 < h.count { data.append(contentsOf: crlf) }
                    }
                    data.append(contentsOf: crlf)
                    data.append(contentsOf: crlf)
                    child.appendBody(to: &data)
                    data.append(contentsOf: crlf)
                }
                data.append(contentsOf: dashes)
                data.append(contentsOf: bUTF8)
                data.append(contentsOf: dashes)
                data.append(contentsOf: crlf)
            }
        }
    }

    private static func isBase64BodyByte(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39)
            || b == 0x2B || b == 0x2F || b == 0x3D || b == 0x0D || b == 0x0A
    }

    private static func containsUTF8(_ haystack: String, needle: [UInt8]) -> Bool {
        guard !needle.isEmpty, haystack.utf8.count >= needle.count else { return false }
        var mutable = haystack
        return mutable.withUTF8 { bytes in
            let count = bytes.count
            let nCount = needle.count
            guard let base = bytes.baseAddress else { return false }
            let first = needle[0]
            var i = 0
            let limit = count - nCount
            while i <= limit {
                #if canImport(Darwin) || canImport(Glibc)
                guard let hit = memchr(base.advanced(by: i), Int32(first), limit - i + 1) else { return false }
                let pos = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit))
                #else
                var pos = i
                while pos <= limit, bytes[pos] != first { pos += 1 }
                if pos > limit { return false }
                #endif
                if bytes[pos..<(pos + nCount)].elementsEqual(needle) { return true }
                i = pos + 1
            }
            return false
        }
    }

    static func build(_ message: OutgoingMessage, bcc: BccHandling, boundary makeBoundary: () -> String) throws -> Data {
        let m = cleaningHeaderText(message)
        try validate(m)
        guard m.htmlBody != nil || m.textBody != nil else { throw MIMEError.missingBody }
        var estimate = (m.htmlBody?.utf8.count ?? 0) + (m.textBody?.utf8.count ?? 0)
        for a in m.attachments { estimate += a.data.count }
        guard estimate <= maxBytes else { throw MIMEError.tooLarge(bytes: estimate) }

        let plain: Node = {
            let text = m.textBody ?? m.htmlBody.map { HTMLText.extract($0, maxBytes: 4 * 1024 * 1024) } ?? ""
            if case .flowed = m.textFormat {
                return .leaf(headers: ["Content-Type: text/plain; charset=utf-8; format=flowed",
                                       "Content-Transfer-Encoding: quoted-printable"],
                             body: HeaderEncoding.quotedPrintable(FlowedText.encode(text)),
                             isBase64Body: false)
            }
            return .leaf(headers: ["Content-Type: text/plain; charset=utf-8", "Content-Transfer-Encoding: quoted-printable"],
                         body: HeaderEncoding.quotedPrintable(text),
                         isBase64Body: false)
        }()
        var bodyNode: Node
        var regular = m.attachments
        if let html = m.htmlBody {
            let htmlLeaf = Node.leaf(headers: ["Content-Type: text/html; charset=utf-8",
                                               "Content-Transfer-Encoding: quoted-printable"],
                                     body: HeaderEncoding.quotedPrintable(html),
                                     isBase64Body: false)
            let inline = m.attachments.filter { $0.isInline && ($0.contentID?.isEmpty == false) }
            regular = m.attachments.filter { !($0.isInline && ($0.contentID?.isEmpty == false)) }
            let htmlSide: Node = inline.isEmpty ? htmlLeaf
                : .multipart(subtype: "related", children: [htmlLeaf] + (try inline.map(attachmentNode)))
            bodyNode = .multipart(subtype: "alternative", children: [plain, htmlSide])
        } else {
            bodyNode = plain
        }
        if !regular.isEmpty {
            bodyNode = .multipart(subtype: "mixed", children: [bodyNode] + (try regular.map(attachmentNode)))
        }

        var generalTexts: [String] = []
        var base64Bodies: [String] = []
        func collect(_ n: Node) {
            switch n {
            case .leaf(let h, let b, let isBase64):
                generalTexts.append(contentsOf: h)
                if isBase64 { base64Bodies.append(b) } else { generalTexts.append(b) }
            case .multipart(_, let c):
                c.forEach(collect)
            }
        }
        collect(bodyNode)
        var used = Set<String>()
        func freshBoundary() throws -> String {
            for _ in 0..<8 {
                let b = makeBoundary()
                if used.contains(b) || b.isEmpty { continue }
                let needle = Array(b.utf8)
                if generalTexts.contains(where: { containsUTF8($0, needle: needle) }) { continue }
                if needle.allSatisfy(isBase64BodyByte),
                   base64Bodies.contains(where: { containsUTF8($0, needle: needle) }) { continue }
                used.insert(b)
                return b
            }
            throw MIMEError.malformed("could not choose a unique multipart boundary")
        }
        func assignBoundaries(_ n: Node) throws -> RenderedNode {
            switch n {
            case .leaf(let h, let b, _): return .leaf(headers: h, body: b)
            case .multipart(let subtype, let children):
                let boundary = try freshBoundary()
                let renderedChildren = try children.map(assignBoundaries)
                return .multipart(subtype: subtype, boundary: boundary, children: renderedChildren)
            }
        }
        let rendered = try assignBoundaries(bodyNode)

        var lines: [String] = ["MIME-Version: 1.0"]
        func add(_ name: String, _ value: String) throws {
            guard let folded = HeaderEncoding.fold(name: name, value: value) else {
                throw MIMEError.invalidHeader("\(name): line too long")
            }
            lines.append(folded)
        }
        func list(_ a: [EmailAddress]) -> String { a.map(format).joined(separator: ", ") }
        try add("Date", rfc5322Date(m.date))
        try add("Message-ID", bracketed(m.messageID))
        try add("From", format(m.from))
        if !m.to.isEmpty { try add("To", list(m.to)) }
        if !m.cc.isEmpty { try add("Cc", list(m.cc)) }
        if bcc == .includeForGmailSubmission, !m.bcc.isEmpty { try add("Bcc", list(m.bcc)) }
        if !m.replyTo.isEmpty { try add("Reply-To", list(m.replyTo)) }
        try add("Subject", HeaderEncoding.unstructured(m.subject, field: "Subject"))
        if let r = m.inReplyTo, !r.isEmpty { try add("In-Reply-To", bracketed(r)) }
        if !m.references.isEmpty { try add("References", m.references.map(bracketed).joined(separator: " ")) }
        for h in m.extraHeaders { try add(h.name, HeaderEncoding.unstructured(h.value, field: h.name)) }
        lines += rendered.headers

        var headerBytes = 4 // "\r\n\r\n"
        for (idx, line) in lines.enumerated() {
            headerBytes += line.utf8.count + (idx + 1 < lines.count ? 2 : 0)
        }
        let totalBytes = headerBytes + rendered.bodyByteCount()
        guard totalBytes <= maxBytes + maxBytes / 3 + 1_000_000 else { throw MIMEError.tooLarge(bytes: totalBytes) }

        var data = Data()
        data.reserveCapacity(totalBytes)
        let crlf: [UInt8] = [0x0D, 0x0A]
        for (idx, line) in lines.enumerated() {
            data.append(contentsOf: line.utf8)
            if idx + 1 < lines.count { data.append(contentsOf: crlf) }
        }
        data.append(contentsOf: crlf)
        data.append(contentsOf: crlf)
        rendered.appendBody(to: &data)
        guard data.count <= maxBytes + maxBytes / 3 + 1_000_000 else { throw MIMEError.tooLarge(bytes: data.count) }
        return data
    }

    private static func attachmentNode(_ a: OutgoingAttachment) throws -> Node {
        let mime = a.mimeType.trimmingCharacters(in: .whitespaces)
        let pieces = mime.split(separator: "/", omittingEmptySubsequences: false)
        guard pieces.count == 2, !pieces[0].isEmpty, !pieces[1].isEmpty,
              pieces.allSatisfy({ $0.unicodeScalars.allSatisfy(mimeTokenChars.contains) }) else {
            throw MIMEError.invalidHeader("attachment mime type")
        }
        var typeParams = ""
        var dispParams = ""
        if !a.filename.isEmpty {
            if HeaderEncoding.isPlainASCII(a.filename) {
                typeParams = "; name=\(HeaderEncoding.quotedString(a.filename))"
                dispParams = "; filename=\(HeaderEncoding.quotedString(a.filename))"
            } else {
                typeParams = "; name=\"\(HeaderEncoding.encodedWords(a.filename))\""
                dispParams = "; " + HeaderEncoding.extendedParameter("filename", a.filename).joined(separator: "; ")
            }
        }
        var headers = [mime.lowercased() + typeParams].map { "Content-Type: " + $0 }
        headers.append("Content-Transfer-Encoding: base64")
        let inline = a.isInline && a.contentID?.isEmpty == false
        headers.append("Content-Disposition: " + (inline ? "inline" : "attachment") + dispParams)
        if inline, let cid = a.contentID {
            let bare = cid.trimmingCharacters(in: contentIDTrimChars)
            guard !bare.isEmpty, bare.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F && $0 != "<" && $0 != ">" })
            else { throw MIMEError.invalidHeader("Content-ID") }
            headers.append("Content-ID: <\(bare)>")
        }
        headers = try headers.map { line in
            let colon = line.firstIndex(of: ":")!
            guard let folded = HeaderEncoding.fold(name: String(line[..<colon]),
                                                   value: String(line[line.index(after: colon)...].dropFirst())) else {
                throw MIMEError.invalidHeader("attachment header too long")
            }
            return folded
        }
        let body = a.data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn,
                                                        .endLineWithLineFeed])
        return .leaf(headers: headers, body: body, isBase64Body: true)
    }

    // Why: names, the subject and filenames are often copied from parsed mail, where a broken encoded word can decode
    // to a control character; a space keeps the text readable and cannot start a header line, so the message still
    // sends. Addresses, IDs and extra headers are still validated
    public static func cleaningHeaderText(_ message: OutgoingMessage) -> OutgoingMessage {
        var m = message
        m.from = cleaned(m.from)
        m.to = m.to.map(cleaned)
        m.cc = m.cc.map(cleaned)
        m.bcc = m.bcc.map(cleaned)
        m.replyTo = m.replyTo.map(cleaned)
        // Why: a trailing space (as in "Re: " for an empty original subject) would force an encoded word
        var subject = HeaderEncoding.replacingControls(m.subject)
        while subject.last == " " { subject.removeLast() }
        m.subject = subject
        if m.attachments.contains(where: { HeaderEncoding.containsControl($0.filename) }) {
            m.attachments = m.attachments.map { a in
                var a = a
                a.filename = HeaderEncoding.replacingControls(a.filename).trimmingCharacters(in: .whitespaces)
                return a
            }
        }
        return m
    }

    private static func cleaned(_ a: EmailAddress) -> EmailAddress {
        guard let name = a.name, HeaderEncoding.containsControl(name) else { return a }
        let clean = HeaderEncoding.replacingControls(name).trimmingCharacters(in: .whitespaces)
        return EmailAddress(name: clean.isEmpty ? nil : clean, email: a.email)
    }

    public static func isValidAddress(_ email: String) -> Bool {
        !email.isEmpty && email.contains("@") && email.unicodeScalars.allSatisfy { !forbiddenAddressChars.contains($0) }
    }

    private static func validate(_ m: OutgoingMessage) throws {
        try validate(address: m.from, in: "From")
        for a in m.to { try validate(address: a, in: "To") }
        for a in m.cc { try validate(address: a, in: "Cc") }
        for a in m.bcc { try validate(address: a, in: "Bcc") }
        for a in m.replyTo { try validate(address: a, in: "Reply-To") }
        func checkID(_ id: String) throws {
            let bad = id.isEmpty || id.unicodeScalars.contains { $0.value <= 0x20 || $0.value >= 0x7F }
            if bad { throw MIMEError.invalidHeader("message id") }
        }
        try checkID(m.messageID)
        if let irt = m.inReplyTo { try checkID(irt) }
        for id in m.references { try checkID(id) }
        for h in m.extraHeaders {
            guard !h.name.isEmpty, h.name.unicodeScalars.allSatisfy(headerNameChars.contains) else {
                throw MIMEError.invalidHeader("header name \(h.name)")
            }
            guard !reservedHeaders.contains(h.name.lowercased()) else {
                throw MIMEError.invalidHeader("reserved header \(h.name)")
            }
            guard !h.value.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) else {
                throw MIMEError.invalidHeader("header value \(h.name)")
            }
        }
    }

    private static func validate(address a: EmailAddress, in field: String) throws {
        guard isValidAddress(a.email) else {
            throw MIMEError.invalidHeader("\(field) address \"\(HeaderEncoding.replacingControls(a.email))\"")
        }
    }

    private static func format(_ a: EmailAddress) -> String {
        guard let name = a.name, !name.isEmpty else { return a.email }
        return "\(HeaderEncoding.phrase(name)) <\(a.email)>"
    }

    private static func bracketed(_ id: String) -> String { id.hasPrefix("<") ? id : "<\(id)>" }

    static func rfc5322Date(_ date: Date) -> String {
        let interval = date.timeIntervalSince1970
        // Why: the formatter uses the Julian calendar before the 1582 reform, and it rounds to milliseconds before
        // dropping the fraction, so dates before 1600 and instants within a few milliseconds of a whole second
        // are left to it
        let whole = interval.rounded(.down)
        let fraction = interval - whole
        guard interval.isFinite, interval >= -11_676_096_000, interval <= 253_402_300_799,
              fraction == 0 || (fraction > 0.002 && fraction < 0.998) else {
            return fallbackDateFormatter.withLock { $0.string(from: date) }
        }
        let secs = Int64(whole)
        let days = secs >= 0 ? secs / 86_400 : (secs - 86_399) / 86_400
        let rem = Int(secs - days * 86_400)
        let hour = rem / 3600
        let minute = (rem % 3600) / 60
        let second = rem % 60
        let dow = Int(((days + 4) % 7 + 7) % 7)

        // Howard Hinnant's civil-from-days algorithm
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = Int(doy - (153 * mp + 2) / 5 + 1)
        let month = Int(mp + (mp < 10 ? 3 : -9))
        let year = Int(yoe + era * 400 + (month <= 2 ? 1 : 0))

        var out = [UInt8]()
        out.reserveCapacity(31)
        out.append(contentsOf: weekdayNames[dow].utf8)
        out.append(UInt8(ascii: ","))
        out.append(0x20)
        out.append(0x30 + UInt8(day / 10))
        out.append(0x30 + UInt8(day % 10))
        out.append(0x20)
        out.append(contentsOf: monthNames[month - 1].utf8)
        out.append(0x20)
        out.append(0x30 + UInt8((year / 1000) % 10))
        out.append(0x30 + UInt8((year / 100) % 10))
        out.append(0x30 + UInt8((year / 10) % 10))
        out.append(0x30 + UInt8(year % 10))
        out.append(0x20)
        out.append(0x30 + UInt8(hour / 10))
        out.append(0x30 + UInt8(hour % 10))
        out.append(UInt8(ascii: ":"))
        out.append(0x30 + UInt8(minute / 10))
        out.append(0x30 + UInt8(minute % 10))
        out.append(UInt8(ascii: ":"))
        out.append(0x30 + UInt8(second / 10))
        out.append(0x30 + UInt8(second % 10))
        out.append(contentsOf: " +0000".utf8)
        return String(decoding: out, as: UTF8.self)
    }
}
