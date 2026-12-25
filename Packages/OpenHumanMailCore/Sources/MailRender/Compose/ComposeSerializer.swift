import Foundation
import SwiftSoup

public enum ComposeSerializer {
    public static func html(_ doc: RichTextDocument, signature: SignatureHTML?, style: ComposeStyle = .default) -> String {
        var out = "<div dir=\"auto\"" + styleAttribute(style) + ">"
        for block in doc.blocks { out += html(block) }
        if doc.blocks.isEmpty { out += paragraphOpen + "<br></p>" }
        out += "</div>"
        if let signature {
            let sanitized = HTMLSanitizer.sanitize(signature.html, options: SanitizerOptions(mode: .compose)).bodyHTML
            if !sanitized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out += "<br><div class=\"gmail_signature\" data-smartmail=\"gmail_signature\">" + sanitized + "</div>"
            }
        }
        return out
    }

    // Why: each block takes its own direction, as in the editor, so a right-to-left paragraph after a left-to-right one
    // is not aligned and punctuated by the first paragraph's direction
    static let paragraphOpen = "<p dir=\"auto\" style=\"margin:0\">"
    static let imageStyle = "max-width:100%;height:auto"

    static func styleAttribute(_ style: ComposeStyle) -> String {
        var declarations: [String] = []
        if let family = style.fontFamily, !family.isEmpty,
           family.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || $0 == " " || $0 == "-") }) {
            declarations.append("font-family:'\(family)',-apple-system,Helvetica,Arial,sans-serif")
        }
        if let size = style.fontSize, size.isFinite {
            declarations.append("font-size:\(Int(min(max(size, 8), 72).rounded()))px")
        }
        return declarations.isEmpty ? "" : " style=\"" + escapeAttribute(declarations.joined(separator: ";")) + "\""
    }

    static func html(_ block: RichTextDocument.Block) -> String {
        switch block {
        case .paragraph(let inlines):
            let content = html(inlines)
            return paragraphOpen + (content.isEmpty ? "<br>" : content) + "</p>"
        case .list(let ordered, let items, let start):
            let tag = ordered ? "ol" : "ul"
            var out = "<" + tag
            if let first = RichTextDocument.listStart(start, ordered: ordered) { out += " start=\"\(first)\"" }
            out += ">"
            for item in items {
                out += "<li dir=\"auto\">"
                if item.count == 1, case .paragraph(let inlines) = item[0] {
                    let content = html(inlines)
                    out += content.isEmpty ? "<br>" : content
                } else {
                    for b in item { out += html(b) }
                }
                out += "</li>"
            }
            return out + "</" + tag + ">"
        case .quote(let blocks):
            return "<blockquote dir=\"auto\" style=\"margin:0 0 0 0.8ex;border-left:1px solid #cccccc;padding-left:1ex\">"
                + blocks.map(html).joined() + "</blockquote>"
        case .image(let ref):
            var out = "<img src=\"" + escapeAttribute(cidURL(ref.contentID)) + "\" alt=\"" + escapeAttribute(ref.alt ?? "") + "\""
            if let w = ref.width, w > 0 { out += " width=\"\(min(w, 10_000))\"" }
            if let h = ref.height, h > 0 { out += " height=\"\(min(h, 10_000))\"" }
            // The width and height are the chosen size; on a narrower screen the picture shrinks to fit, keeping its shape
            return out + " style=\"" + imageStyle + "\">"
        }
    }

    static func html(_ inlines: [RichTextDocument.Inline]) -> String {
        let flat = flatText(inlines)
        var keep = Set<Int>()
        let scalars = Array(flat.unicodeScalars)
        // A space at a line's edge (the block's, or next to a line break) or after another space would collapse
        for (i, s) in scalars.enumerated() where s == " " {
            if i == 0 || i == scalars.count - 1 || scalars[i - 1] == " " || scalars[i - 1] == "\n" || scalars[i + 1] == "\n" {
                keep.insert(i)
            }
        }
        var offset = 0
        return html(inlines, keep: keep, offset: &offset)
    }

    private static func html(_ inlines: [RichTextDocument.Inline], keep: Set<Int>, offset: inout Int) -> String {
        var out = ""
        for inline in inlines {
            switch inline {
            case .text(let s, let marks):
                var text = ""
                for scalar in s.unicodeScalars {
                    switch scalar {
                    case "&": text += "&amp;"
                    case "<": text += "&lt;"
                    case ">": text += "&gt;"
                    case " ": text += keep.contains(offset) ? "&nbsp;" : " "
                    case "\t": text += "&nbsp;&nbsp;&nbsp;&nbsp;"
                    case "\n": text += "<br>"
                    case "\u{0}": break
                    default: text.unicodeScalars.append(scalar)
                    }
                    offset += 1
                }
                out += wrap(text, marks)
            case .link(let url, let inner):
                let content = html(inner, keep: keep, offset: &offset)
                if let href = linkHref(url) {
                    out += "<a href=\"" + escapeAttribute(href) + "\">" + content + "</a>"
                } else {
                    out += content
                }
            case .lineBreak:
                out += "<br>"
                offset += 1
            case .mention(let mention):
                let label = mention.label
                offset += label.unicodeScalars.count
                out += "<a href=\"" + escapeAttribute("mailto:" + mention.email) + "\">" + escapeText(label) + "</a>"
            }
        }
        return out
    }

    static func flatText(_ inlines: [RichTextDocument.Inline]) -> String {
        inlines.map { inline -> String in
            switch inline {
            case .text(let s, _): return s
            case .link(_, let inner): return flatText(inner)
            case .lineBreak: return "\n"
            case .mention(let m): return m.label
            }
        }.joined()
    }

    static func wrap(_ text: String, _ marks: RichTextDocument.Marks) -> String {
        var out = text
        if marks.contains(.code) { out = "<code>" + out + "</code>" }
        if marks.contains(.strikethrough) { out = "<s>" + out + "</s>" }
        if marks.contains(.underline) { out = "<u>" + out + "</u>" }
        if marks.contains(.italic) { out = "<em>" + out + "</em>" }
        if marks.contains(.bold) { out = "<strong>" + out + "</strong>" }
        return out
    }

    static func linkHref(_ url: URL) -> String? {
        guard case .allow(let href) = URLPolicy.classify(url.absoluteString, context: .link) else { return nil }
        return href
    }

    static func cidURL(_ contentID: String) -> String {
        "cid:" + String(InlineParts.urlString(forContentID: contentID).dropFirst(URLPolicy.inlinePartScheme.count + 1))
    }

    public static func plainText(_ doc: RichTextDocument, signature: SignatureHTML?) -> String {
        var lines: [String] = []
        for block in doc.blocks { lines += text(block, indent: "") }
        // The signature separator keeps its space, also when it is part of the text (a plain draft reopened from Gmail)
        var out = lines.map { line in
            line == "-- " ? line : line.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }.joined(separator: "\n")
        if let signature {
            let sig = (signature.text ?? PlainTextExtractor.text(fromHTML: signature.html, keepQuotes: true))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !sig.isEmpty { out += (out.isEmpty ? "" : "\n\n") + "-- \n" + sig }
        }
        return out
    }

    // Removes what the pattern `\s+$` removed: trailing Unicode White_Space scalars
    static func trimTrailingWhitespace(_ line: String) -> String {
        let scalars = line.unicodeScalars
        var end = scalars.endIndex
        while end > scalars.startIndex {
            let previous = scalars.index(before: end)
            guard scalars[previous].properties.isWhitespace else { break }
            end = previous
        }
        return end == scalars.endIndex ? line : String(scalars[scalars.startIndex..<end])
    }

    static func text(_ block: RichTextDocument.Block, indent: String) -> [String] {
        switch block {
        case .paragraph(let inlines):
            return text(inlines).components(separatedBy: "\n").map { indent + $0 }
        case .list(let ordered, let items, let start):
            var lines: [String] = []
            let firstNumber = RichTextDocument.listStart(start, ordered: ordered) ?? 1
            for (n, item) in items.enumerated() {
                let marker = ordered ? "\(firstNumber + n). " : "- "
                let continuation = indent + String(repeating: " ", count: marker.count)
                var first = true
                for b in item {
                    for line in text(b, indent: "") {
                        if first { lines.append(indent + marker + line); first = false } else { lines.append(continuation + line) }
                    }
                }
                if first { lines.append(indent + marker.trimmingCharacters(in: .whitespaces)) }
            }
            return lines
        case .quote(let blocks):
            return blocks.flatMap { text($0, indent: "") }.map { indent + "> " + $0 }
        case .image(let ref):
            return [indent + "[" + ((ref.alt?.isEmpty == false ? ref.alt : nil).map { "image: " + $0 } ?? "image") + "]"]
        }
    }

    static func text(_ inlines: [RichTextDocument.Inline]) -> String {
        inlines.map { inline -> String in
            switch inline {
            case .text(let s, _):
                return s
            case .link(let url, let inner):
                let label = text(inner)
                let target = url.absoluteString.hasPrefix("mailto:") ? String(url.absoluteString.dropFirst(7)) : url.absoluteString
                return label == target || label == url.absoluteString || label.isEmpty ? target : label + " (" + target + ")"
            case .lineBreak:
                return "\n"
            case .mention(let m):
                return m.label
            }
        }.joined()
    }
}
