import Foundation
import MailModel
import MailRender
import OpenHumanCore
import OpenHumanMIME
import Testing
@testable import OpenHumanStore
@testable import OpenHumanSync

// Runs every corpus message through parse, decode, body selection, sanitize and render, plain text, the search
// document, and reply and forward drafts that are serialized and parsed back. Work is bounded by size caps that
// are asserted, so a hang shows up as a time-limit failure rather than a slow pass.
@Suite("Tricky mail corpus")
struct TrickyMailCorpusTests {
    @Test func corpusListsEveryFixtureFile() throws {
        let files = try FileManager.default.contentsOfDirectory(at: TrickyMail.directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "eml" }.map { $0.deletingPathExtension().lastPathComponent }
        #expect(Set(files) == Set(TrickyMail.files.map(\.name)), "fixtures in \(TrickyMail.directory.path)")
        #expect(TrickyMail.all.count >= 50)
        #expect(Set(TrickyMail.all.map(\.name)).count == TrickyMail.all.count)
    }

    @Test(.timeLimit(.minutes(2)), arguments: TrickyMail.all)
    func messageKeepsEveryInvariant(_ mail: TrickyMail) async throws {
        var run = TrickyRun()
        await run.check(mail)
        run.report(mail)
    }
}

struct TrickyRun {
    var problems: [TrickyInvariant: [String]] = [:]

    mutating func note(_ invariant: TrickyInvariant, _ problem: String) {
        problems[invariant, default: []].append(problem)
    }

    func report(_ mail: TrickyMail) {
        for invariant in TrickyInvariant.allCases {
            let found = problems[invariant] ?? []
            let record = {
                for problem in found {
                    Issue.record(Comment(rawValue: "\(mail.name) [\(invariant.rawValue)]: \(problem.prefix(600))"))
                }
            }
            if let reason = mail.known[invariant] {
                withKnownIssue(Comment(rawValue: reason)) { record() }
            } else {
                record()
            }
        }
    }

    mutating func check(_ mail: TrickyMail) async {
        let raw: Data
        let parsed: ParsedMessage
        do {
            raw = try mail.load()
            parsed = try MIMEParser.parse(rfc822: raw)
        } catch {
            note(.parses, "parse failed: \(error)")
            return
        }
        let budget = raw.count
        if parsed.warnings.count > 250 { note(.bounded, "\(parsed.warnings.count) parse warnings") }
        if parsed.attachments.count > 2000 { note(.bounded, "\(parsed.attachments.count) attachments") }

        let content = TrickyPipeline.content(parsed)
        let renderer = MessageRenderer()
        let format = TrickyPipeline.plainFormat(content.textFormat)
        let blocked = renderer.render(content, context: TrickyPipeline.context(parsed, allowRemoteImages: false, format: format))
        let allowed = renderer.render(content, context: TrickyPipeline.context(parsed, allowRemoteImages: true, format: format))
        let reader = TrickyPipeline.readerText(content, rendered: blocked, isForward: ForwardSubject.isForward(parsed.subject))
        let searchDoc = TrickyPipeline.searchDocument(parsed)

        checkStable(mail, raw: raw, parsed: parsed, content: content, format: format, blocked: blocked, searchDoc: searchDoc)
        checkBounds(blocked: blocked, searchDoc: searchDoc, budget: budget)
        checkRendered(mail, parsed: parsed, blocked: blocked, allowed: allowed)
        checkText(mail, reader: reader, rendered: blocked)
        checkSearch(mail, searchDoc: searchDoc)
        checkEncoding(mail, parsed: parsed, reader: reader, searchDoc: searchDoc)
        checkHeaders(mail, parsed: parsed)
        await checkCompose(mail, parsed: parsed, mode: .reply, invariant: .reply, budget: budget)
        await checkCompose(mail, parsed: parsed, mode: .forward, invariant: .forward, budget: budget)
    }

    mutating func checkStable(_ mail: TrickyMail, raw: Data, parsed: ParsedMessage, content: MessageContent,
                              format: PlainTextFormat, blocked: RenderedBody, searchDoc: String) {
        if (try? MIMEParser.parse(rfc822: raw)) != parsed { note(.stable, "a second parse differs") }
        let context = TrickyPipeline.context(parsed, allowRemoteImages: false, format: format)
        if MessageRenderer().render(content, context: context) != blocked {
            note(.stable, "a second render differs")
        }
        if PlainTextExtractor.extract(content, format: format) != PlainTextExtractor.extract(content, format: format) {
            note(.stable, "plain text extraction differs between runs")
        }
        if TrickyPipeline.searchDocument(parsed) != searchDoc { note(.stable, "the search document differs between runs") }
    }

    mutating func checkBounds(blocked: RenderedBody, searchDoc: String, budget: Int) {
        if case .html(let r) = blocked, r.html.utf8.count > 8 * budget + 256 * 1024 {
            note(.bounded, "rendered \(r.html.utf8.count) bytes from \(budget) input bytes")
        }
        if searchDoc.utf8.count > 32 * 1024 { note(.bounded, "search document is \(searchDoc.utf8.count) bytes") }
    }

    mutating func checkRendered(_ mail: TrickyMail, parsed: ParsedMessage, blocked: RenderedBody, allowed: RenderedBody) {
        guard case .html(let shut) = blocked else { return }
        for problem in TrickyHTML.activeContent(TrickyHTML.withoutReaderStyles(shut.html), reader: true) {
            note(.safe, problem)
        }
        if case .html(let loaded) = allowed {
            for problem in TrickyHTML.activeContent(TrickyHTML.withoutReaderStyles(loaded.html), reader: true) {
                note(.safe, "with images allowed: \(problem)")
            }
        }

        for problem in TrickyHTML.remoteReferences(TrickyHTML.withoutReaderStyles(shut.html)) {
            note(.remote, "loads before allowed: \(problem)")
        }
        if !shut.html.contains("img-src ohcid: data:;") { note(.remote, "the blocked policy allows remote images") }
        if mail.remoteImages {
            if !shut.hasRemoteContent && shut.blockedCount == 0 { note(.remote, "blocked images are not reported") }
            if case .html(let loaded) = allowed {
                if TrickyHTML.remoteReferences(loaded.html).isEmpty { note(.remote, "no remote image loads once allowed") }
            } else {
                note(.remote, "allowing images changed the body kind")
            }
        }
        for tracker in mail.trackers {
            if shut.html.contains(tracker) { note(.remote, "tracker \(tracker) present") }
            if case .html(let loaded) = allowed, loaded.html.contains(tracker) { note(.remote, "tracker \(tracker) present when allowed") }
        }

        for id in TrickyHTML.references(in: shut.html, scheme: URLPolicy.inlinePartScheme) {
            let resolved = parsed.attachments.contains { part in
                (part.contentID.map { InlineParts.matches($0, id) } ?? false) && !(part.inlineData?.isEmpty ?? true)
            }
            if !resolved { note(.inline, "inline image \(id) has no part and no placeholder") }
        }
        let lower = shut.html.lowercased()
        if lower.contains("=\"cid:") || lower.contains("(cid:") || lower.contains("('cid:") {
            note(.inline, "a cid: reference reached the reader unrewritten")
        }

        for expected in mail.markup where !shut.html.contains(expected) { note(.markup, "lost \(expected)") }
    }

    mutating func checkText(_ mail: TrickyMail, reader: TrickyReaderText, rendered: RenderedBody) {
        if mail.hasText, TrickyText.normalized(reader.visible).isEmpty { note(.text, "no visible text") }
        for snippet in mail.snippets where !TrickyText.contains(reader.visible, snippet) {
            note(.text, "not visible: \(snippet)")
        }
        for snippet in mail.folded where !TrickyText.contains(reader.all, snippet) {
            note(.text, "missing even with quotes expanded: \(snippet)")
        }
        for snippet in mail.once {
            let count = TrickyText.occurrences(of: snippet, in: reader.visible)
            if count != 1 { note(.text, "shown \(count) times: \(snippet)") }
        }
        if case .html(let r) = rendered {
            let text = TrickyHTML.text(of: r.html)
            for snippet in mail.snippets + mail.folded where !TrickyText.contains(text, snippet) {
                note(.text, "not in the rendered document: \(snippet)")
            }
        }
    }

    mutating func checkSearch(_ mail: TrickyMail, searchDoc: String) {
        for snippet in mail.snippets {
            let query = SearchTextNormalizer.normalizeField(snippet)
            if !TrickyText.contains(searchDoc, query) { note(.search, "not searchable: \(snippet)") }
        }
    }

    mutating func checkEncoding(_ mail: TrickyMail, parsed: ParsedMessage, reader: TrickyReaderText, searchDoc: String) {
        var fields: [(String, String)] = [("subject", parsed.subject), ("from", parsed.from?.name ?? ""),
                                          ("reader text", reader.all), ("search", searchDoc)]
        fields += parsed.attachments.map { ("attachment name", $0.filename) }
        for (label, value) in fields {
            for problem in TrickyText.encodingProblems(value, allowReplacement: !mail.validSource) {
                note(.encoding, "\(label): \(problem)")
            }
        }
    }

    mutating func checkHeaders(_ mail: TrickyMail, parsed: ParsedMessage) {
        if let subject = mail.subject, parsed.subject != subject { note(.headers, "subject \"\(parsed.subject)\"") }
        if let part = mail.subjectContains, !parsed.subject.contains(part) { note(.headers, "subject \"\(parsed.subject)\"") }
        if let name = mail.fromName, parsed.from?.name != name { note(.headers, "sender name \(parsed.from?.name ?? "nil")") }
        if let list = mail.listID, parsed.listID != list { note(.headers, "list id \(parsed.listID ?? "nil")") }
        if mail.listID != nil, parsed.listUnsubscribe == nil { note(.headers, "no List-Unsubscribe") }
        if GmailMapper.hasCalendarPart(parsed) != mail.calendar { note(.headers, "calendar invite flag is wrong") }
        let names = Set(parsed.attachments.map(\.filename))
        for name in mail.attachments where !names.contains(name) { note(.headers, "attachment \(name) missing from \(names.sorted())") }
    }

    mutating func checkCompose(_ mail: TrickyMail, parsed: ParsedMessage, mode: ComposeMode, invariant: TrickyInvariant,
                               budget: Int) async {
        let result: TrickyComposed
        do {
            result = try await TrickyPipeline.compose(parsed, mode: mode)
        } catch {
            note(invariant, "could not build the \(mode.rawValue): \(error)")
            return
        }
        let out = result.outgoing
        let back = result.back
        if result.raw.count > 8 * budget + 64 * 1024 { note(invariant, "serialized to \(result.raw.count) bytes") }

        if back.subject != out.subject { note(invariant, "subject came back as \"\(back.subject)\"") }
        if back.from?.email != out.from.email { note(invariant, "sender came back as \(back.from?.email ?? "nil")") }
        if back.to.map(\.email) != out.to.map(\.email) || back.cc.map(\.email) != out.cc.map(\.email) {
            note(invariant, "recipients came back as \(back.to.map(\.email)) cc \(back.cc.map(\.email))")
        }
        if TrickyText.bareID(back.inReplyTo) != TrickyText.bareID(out.inReplyTo)
            || back.references.map({ TrickyText.bareID($0) }) != out.references.map({ TrickyText.bareID($0) }) {
            note(invariant, "threading headers came back as \(back.inReplyTo ?? "nil") \(back.references)")
        }
        if TrickyText.lines(back.htmlBody) != TrickyText.lines(out.htmlBody) { note(invariant, "HTML body changed in transit") }
        if TrickyText.lines(back.textBody) != TrickyText.lines(out.textBody) { note(invariant, "text body changed in transit") }
        let sent = TrickyAttachmentKey.counts(out.attachments.map { TrickyAttachmentKey($0.filename, $0.mimeType, $0.data) })
        let received = TrickyAttachmentKey.counts(back.attachments.map(TrickyAttachmentKey.init))
        if sent != received { note(invariant, "attachments changed in transit") }

        let quotedText = back.textBody ?? ""
        let quotedHTML = HTMLText.extract(back.htmlBody ?? "", maxBytes: 4 << 20)
        for snippet in mail.snippets {
            if !TrickyText.contains(quotedText, snippet) { note(invariant, "text quote lacks: \(snippet)") }
            if !TrickyText.contains(quotedHTML, snippet) { note(invariant, "HTML quote lacks: \(snippet)") }
        }
        for id in TrickyHTML.references(in: back.htmlBody ?? "", scheme: "cid") {
            let carried = back.attachments.contains { $0.isInline && ($0.contentID.map { InlineParts.matches($0, id) } ?? false) }
            if !carried { note(invariant, "quoted cid:\(id) has no image part") }
        }
        for problem in TrickyHTML.activeContent(back.htmlBody ?? "", reader: false) {
            note(invariant, "quoted HTML: \(problem)")
        }

        guard mode == .forward else { return }
        let shown = Set(TrickyHTML.references(in: parsed.htmlBody ?? "", scheme: "cid"))
        let kept = TrickyAttachmentKey.counts(back.attachments.map(TrickyAttachmentKey.init))
        for part in parsed.attachments {
            let quotedInline = part.isInline && shown.contains { id in part.contentID.map { InlineParts.matches($0, id) } ?? false }
            guard !quotedInline else { continue }
            if kept[TrickyAttachmentKey(part)] == nil { note(invariant, "dropped attachment \(part.filename)") }
        }
    }
}

struct TrickyReaderText {
    var visible: String
    var all: String
}

struct TrickyComposed {
    var outgoing: OutgoingMessage
    var raw: Data
    var back: ParsedMessage
}

struct TrickyAttachmentKey: Hashable {
    var filename: String
    var mimeType: String
    var data: Data

    init(_ filename: String, _ mimeType: String, _ data: Data) {
        self.filename = filename
        self.mimeType = mimeType.lowercased()
        self.data = data
    }

    init(_ part: ParsedAttachment) {
        self.init(part.filename, part.mimeType, part.inlineData ?? Data())
    }

    static func counts(_ keys: [TrickyAttachmentKey]) -> [TrickyAttachmentKey: Int] {
        keys.reduce(into: [:]) { $0[$1, default: 0] += 1 }
    }
}

enum TrickyPipeline {
    static let me = EmailAddress(name: "Corpus Tester", email: "me@example.org")
    static let fixedDate = Date(timeIntervalSince1970: 1_796_000_000)

    // As the store hands a body to the reader: the HTML and text parts as parsed, with the text part's format
    static func content(_ parsed: ParsedMessage) -> MessageContent {
        let format: MessageTextFormat
        switch parsed.textBody == nil ? .fixed : parsed.textFormat {
        case .fixed: format = .fixed
        case .flowed(let delSp): format = .flowed(delSp: delSp)
        }
        return MessageContent(html: parsed.htmlBody, text: parsed.textBody, textFormat: format)
    }

    // As the reader builds it: the forward hint from the subject and the Content-IDs of the message's parts
    static func context(_ parsed: ParsedMessage, allowRemoteImages: Bool, format: PlainTextFormat) -> RenderContext {
        RenderContext(allowRemoteImages: allowRemoteImages, textFormat: format,
                      isForward: ForwardSubject.isForward(parsed.subject),
                      inlineContentIDs: Set(parsed.attachments.compactMap(\.contentID)))
    }

    static func plainFormat(_ format: MessageTextFormat) -> PlainTextFormat {
        switch format {
        case .fixed: .fixed
        case .flowed(let delSp): .flowed(delSp: delSp)
        }
    }

    static func logicalText(_ parsed: ParsedMessage) -> String? {
        guard let text = parsed.textBody else { return nil }
        switch parsed.textFormat {
        case .fixed: return text
        case .flowed(let delSp): return FlowedText.decode(text, delSp: delSp)
        }
    }

    static func searchDocument(_ parsed: ParsedMessage) -> String {
        SearchTextNormalizer.normalizeBody(GmailMapper.bodyUpsert(parsed).0.searchText)
    }

    static func readerText(_ content: MessageContent, rendered: RenderedBody, isForward: Bool) -> TrickyReaderText {
        switch rendered {
        case .html:
            let html = content.html ?? ""
            return TrickyReaderText(visible: PlainTextExtractor.text(fromHTML: html, keepQuotes: false, isForward: isForward),
                                    all: PlainTextExtractor.text(fromHTML: html, keepQuotes: true))
        case .plain(let document):
            let visible = document.blocks.compactMap { block -> String? in
                if case .quote = block { return nil }
                return block.text
            }
            return TrickyReaderText(visible: visible.joined(separator: "\n\n"),
                                    all: document.blocks.map(\.text).joined(separator: "\n\n"))
        case .empty:
            return TrickyReaderText(visible: "", all: "")
        }
    }

    // The draft path the engine takes: skeleton, forwarded attachments, merge, DraftMessage, MIMEBuilder; then parse it
    static func compose(_ parsed: ParsedMessage, mode: ComposeMode) async throws -> TrickyComposed {
        let items = parsed.attachments.enumerated().map { index, part in
            AttachmentItem(id: Int64(index + 1), messageRowID: MessageRowID(rawValue: 1), partID: part.partID,
                           filename: part.filename, mimeType: part.mimeType, size: part.size, contentID: part.contentID,
                           isInline: part.isInline)
        }
        let context = ReplyContext(messageID: parsed.messageID, references: parsed.references, inReplyTo: parsed.inReplyTo,
                                   subject: parsed.subject, from: parsed.from, to: parsed.to, cc: parsed.cc,
                                   replyTo: parsed.replyTo, date: parsed.date ?? fixedDate, htmlBody: parsed.htmlBody,
                                   textBody: logicalText(parsed), gmailThreadID: "",
                                   inlineContentIDs: mode == .forward ? DraftSkeleton.carriedContentIDs(items) : nil)
        let skeleton = ReplyComposer.skeleton(for: context, mode: mode == .forward ? .forward : .reply,
                                              myAddresses: [me.email], locale: Locale(identifier: "en_US_POSIX"),
                                              timeZone: TimeZone(identifier: "UTC") ?? .current)
        let forwarded = mode == .forward ? DraftSkeleton.forwardedAttachments(items, html: skeleton.quotedHTML) : []
        var draftContent = ComposeSupport.merge(nil, skeleton, forwarded: forwarded)
        draftContent.from = me
        let draft = DraftListItem(id: DraftID("tricky-mail-\(mode.rawValue)"), accountID: AccountID(1), composeMode: mode,
                                  content: draftContent, origin: .user, reviewState: .none, state: .editing, isDirty: false,
                                  hasRemoteConflict: false, updatedAt: fixedDate,
                                  extraHeaders: ComposeSupport.threadingHeaders(skeleton))
        let attachments = parsed.attachments
        let message = try await DraftMessage.make(draft, account: nil, date: fixedDate) { attachment in
            guard let id = attachment.sourceAttachmentID, id >= 1, Int(id) <= attachments.count else {
                throw DraftMessage.Failure.attachmentMissing(attachment.filename)
            }
            return attachments[Int(id) - 1].inlineData ?? Data()
        }
        let raw = try message.raw(forSend: true)
        return TrickyComposed(outgoing: message.outgoing, raw: raw, back: try MIMEParser.parse(rfc822: raw))
    }
}

enum TrickyText {
    // NFC, with every run of whitespace (including no-break space) collapsed to one space
    static func normalized(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in s.precomposedStringWithCanonicalMapping.unicodeScalars {
            if scalar.properties.isWhitespace || scalar == "\u{00A0}" {
                pendingSpace = !out.isEmpty
                continue
            }
            if pendingSpace {
                out.append(" ")
                pendingSpace = false
            }
            out.append(scalar)
        }
        return String(out)
    }

    static func contains(_ haystack: String, _ needle: String) -> Bool {
        normalized(haystack).contains(normalized(needle))
    }

    static func occurrences(of needle: String, in haystack: String) -> Int {
        let h = normalized(haystack)
        let n = normalized(needle)
        guard !n.isEmpty else { return 0 }
        var count = 0
        var searchRange = h.startIndex..<h.endIndex
        while let found = h.range(of: n, range: searchRange) {
            count += 1
            searchRange = found.upperBound..<h.endIndex
        }
        return count
    }

    static let mojibakeMarkers = ["\u{E2}\u{20AC}", "\u{C3}\u{A9}", "\u{C3}\u{A8}", "\u{C3}\u{BC}", "\u{C3}\u{B6}",
                                  "\u{C3}\u{A4}", "\u{C3}\u{178}", "\u{C3}\u{B1}", "\u{C3}\u{A1}", "\u{C3}\u{B3}",
                                  "\u{C3}\u{AD}", "\u{C3}\u{BA}", "\u{C3}\u{A7}"]

    static func encodingProblems(_ text: String, allowReplacement: Bool) -> [String] {
        var problems: [String] = []
        if !allowReplacement, text.unicodeScalars.contains("\u{FFFD}") { problems.append("contains U+FFFD") }
        if text.unicodeScalars.contains(where: { $0.value >= 0x80 && $0.value <= 0x9F }) {
            problems.append("contains C1 control characters")
        }
        for marker in mojibakeMarkers where text.unicodeScalars.trickyContains(marker.unicodeScalars) {
            problems.append("contains mojibake \"\(marker)\"")
        }
        return problems
    }

    static func lines(_ s: String?) -> String? {
        s?.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    static func bareID(_ id: String?) -> String? {
        id?.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
    }
}

extension String.UnicodeScalarView {
    func trickyContains(_ needle: String.UnicodeScalarView) -> Bool {
        let n = Array(needle)
        guard let first = n.first else { return true }
        var index = startIndex
        while index != endIndex {
            if self[index] == first {
                var a = index
                var matched = true
                for scalar in n {
                    guard a != endIndex, self[a] == scalar else { matched = false; break }
                    a = self.index(after: a)
                }
                if matched { return true }
            }
            index = self.index(after: index)
        }
        return false
    }
}

enum TrickyHTML {
    // The reader's own stylesheets are trusted and are not part of the message
    static func withoutReaderStyles(_ document: String) -> String {
        var out = document
        for id in ["oh-base", "oh-structure"] {
            guard let open = out.range(of: "<style id=\"\(id)\">"),
                  let close = out.range(of: "</style>", range: open.upperBound..<out.endIndex) else { continue }
            out.removeSubrange(open.lowerBound..<close.upperBound)
        }
        return out
    }

    // Text of the rendered message body, with tags removed and the reader's escapes undone
    static func text(of document: String) -> String {
        let body = document.range(of: "<div id=\"oh-root\">").map { String(document[$0.upperBound...]) } ?? document
        var out = String.UnicodeScalarView()
        var inTag = false
        for scalar in body.unicodeScalars {
            if scalar == "<" { inTag = true; continue }
            if scalar == ">", inTag { inTag = false; continue }
            if !inTag { out.append(scalar) }
        }
        return String(out).replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    static func decodeNumericReferences(_ s: String) -> String {
        guard s.contains("&#") else { return s }
        let scalars = Array(s.unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        while i < scalars.count {
            if scalars[i] == "&", i + 2 < scalars.count, scalars[i + 1] == "#" {
                var j = i + 2
                let hex = scalars[j] == "x" || scalars[j] == "X"
                if hex { j += 1 }
                var digits = ""
                while j < scalars.count, digits.count < 8,
                      hex ? scalars[j].properties.isASCIIHexDigit : (48...57).contains(scalars[j].value) {
                    digits.unicodeScalars.append(scalars[j])
                    j += 1
                }
                if !digits.isEmpty, let value = UInt32(digits, radix: hex ? 16 : 10), let decoded = Unicode.Scalar(value) {
                    out.append(decoded)
                    if j < scalars.count, scalars[j] == ";" { j += 1 }
                    i = j
                    continue
                }
            }
            out.append(scalars[i])
            i += 1
        }
        return String(out)
    }

    static let activeTags = ["<script", "<iframe", "<frame", "<object", "<embed", "<applet", "<form", "<input", "<button",
                             "<textarea", "<select", "<svg", "<math", "<base", "<link", "<portal"]
    static let activeSchemes = ["javascript:", "vbscript:", "livescript:", "data:text/html", "data:image/svg",
                                "data:application"]
    static let activeCSS = ["expression(", "-moz-binding", "behavior:", "@import"]

    // Script, handlers and other active content, after undoing the numeric escapes and URL whitespace that hide them
    static func activeContent(_ html: String, reader: Bool) -> [String] {
        let decoded = decodeNumericReferences(html).lowercased()
        let compact = String(decoded.unicodeScalars.filter { $0 != "\t" && $0 != "\n" && $0 != "\r" && $0 != "\0" })
        var problems: [String] = []
        for tag in activeTags where decoded.contains(tag) { problems.append("contains \(tag)") }
        if reader {
            if decoded.contains("http-equiv=\"refresh\"") { problems.append("contains a meta refresh") }
        } else if decoded.contains("<meta") {
            problems.append("contains <meta")
        }
        for scheme in activeSchemes where compact.contains(scheme) { problems.append("contains \(scheme)") }
        for css in activeCSS where decoded.contains(css) { problems.append("contains \(css)") }
        for attribute in [" srcdoc=", " formaction=", " xlink:href="] where decoded.contains(attribute) {
            problems.append("contains\(attribute)")
        }
        let handler = try? NSRegularExpression(pattern: "<[a-z][^>]*\\son[a-z]+\\s*=")
        if let handler, handler.firstMatch(in: decoded, range: NSRange(decoded.startIndex..., in: decoded)) != nil {
            problems.append("contains an event handler")
        }
        return problems
    }

    static let remoteNeedles = ["src=\"http", "src='http", "src=\"//", "background=\"http", "url(http", "url(\"http",
                                "url('http", "url(//", "url(\"//", "srcset", "poster="]

    static func remoteReferences(_ document: String) -> [String] {
        let lower = document.lowercased()
        return remoteNeedles.filter { lower.contains($0) }
    }

    // Identifiers after "<scheme>:" in attribute values and CSS, as the reader and the quoting code write them
    static func references(in html: String, scheme: String) -> [String] {
        let marker = scheme + ":"
        let stops: Set<Character> = ["\"", "'", ")", ">", "<", " ", "\t", "\n", "\r", "&"]
        var ids: [String] = []
        var searchStart = html.startIndex
        while let found = html.range(of: marker, options: .caseInsensitive, range: searchStart..<html.endIndex) {
            searchStart = found.upperBound
            if found.lowerBound > html.startIndex {
                let before = html[html.index(before: found.lowerBound)]
                if before.isLetter || before.isNumber { continue }
            }
            let id = String(html[found.upperBound...].prefix { !stops.contains($0) })
            if let normalized = InlineParts.contentID(fromString: URLPolicy.inlinePartScheme + ":" + id) {
                ids.append(normalized)
            }
        }
        return ids
    }
}
