import Foundation

enum HeaderEncoding {
    private static let hexUpper: [UInt8] = Array("0123456789ABCDEF".utf8)
    private static let atextSet = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-/=?^_`{|}~ "
    )

    static func isPlainASCII(_ s: String) -> Bool {
        s.utf8.allSatisfy { $0 >= 0x20 && $0 < 0x7F }
    }

    static let encodedWordBytes = 45

    // Why: a subject word longer than a header line cannot be folded; one over 998 bytes made the message (often a
    // reply to such a subject) impossible to build. Encoded words split it into short pieces.
    static let longestPlainSubjectWord = 76

    static func unstructured(_ s: String, field: String? = nil) -> String {
        let plain = isPlainASCII(s) && !s.contains("=?") && s.first != " " && s.last != " "
        let subject = field?.caseInsensitiveCompare("Subject") == .orderedSame
        if plain, !subject || !s.split(separator: " ").contains(where: { $0.utf8.count > longestPlainSubjectWord }) {
            return s
        }
        return encodedWords(s, firstWordBytes: field.map { firstWordBytes(after: $0.utf8.count + 2) } ?? encodedWordBytes)
    }

    // Why: a full-size first word does not fit after a long field name, so the fold would leave the first line empty
    // ("Subject:" alone), which some filters score as suspicious; RFC 2047 limits such lines to 76 characters
    static func firstWordBytes(after prefix: Int) -> Int {
        let base64 = (76 - prefix - 12) / 4 * 4
        let bytes = base64 / 4 * 3
        return bytes >= 4 ? min(bytes, encodedWordBytes) : encodedWordBytes
    }

    static func encodedWords(_ s: String, firstWordBytes: Int = encodedWordBytes) -> String {
        var words: [String] = []
        var chunk = [UInt8]()
        chunk.reserveCapacity(encodedWordBytes)
        func flush() {
            guard !chunk.isEmpty else { return }
            words.append("=?UTF-8?B?" + Data(chunk).base64EncodedString() + "?=")
            chunk.removeAll(keepingCapacity: true)
        }
        for scalar in s.unicodeScalars {
            let utf8 = scalar.utf8
            if chunk.count + utf8.count > (words.isEmpty ? firstWordBytes : encodedWordBytes) { flush() }
            chunk.append(contentsOf: utf8)
        }
        flush()
        return words.isEmpty ? "=?UTF-8?B??=" : words.joined(separator: " ")
    }

    static func quotedString(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func phrase(_ name: String) -> String {
        if !isPlainASCII(name) || name.contains("=?") || name.first == " " || name.last == " " { return encodedWords(name) }
        if name.unicodeScalars.allSatisfy({ atextSet.contains($0) }) && !name.contains("  ") { return name }
        return quotedString(name)
    }

    static func percentEncode(_ s: String) -> String {
        let utf8 = s.utf8
        var out = [UInt8]()
        out.reserveCapacity(utf8.count + utf8.count / 2)
        for b in utf8 {
            switch b {
            case 48...57, 65...90, 97...122, UInt8(ascii: "."), UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "~"):
                out.append(b)
            default:
                out.append(UInt8(ascii: "%"))
                out.append(hexUpper[Int(b >> 4)])
                out.append(hexUpper[Int(b & 0x0F)])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func extendedParameter(_ name: String, _ value: String) -> [String] {
        let encoded = percentEncode(value)
        if encoded.utf8.count <= 60 { return ["\(name)*=UTF-8''\(encoded)"] }
        var chunks: [String] = []
        var current = ""
        var i = encoded.startIndex
        while i < encoded.endIndex {
            let step = encoded[i] == "%" ? 3 : 1
            let end = encoded.index(i, offsetBy: step)
            if current.utf8.count + step > 60 { chunks.append(current); current = "" }
            current += encoded[i..<end]
            i = end
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks.enumerated().map { index, chunk in
            index == 0 ? "\(name)*0*=UTF-8''\(chunk)" : "\(name)*\(index)*=\(chunk)"
        }
    }

    static func quotedPrintable(_ text: String) -> String {
        var mutable = text
        return mutable.withUTF8 { bytes in
            let count = bytes.count
            guard count > 0 else { return "" }
            var out = [UInt8]()
            out.reserveCapacity(count + count / 16 + 16)
            hexUpper.withUnsafeBufferPointer { hexBuf in
                guard let hex = hexBuf.baseAddress else { return }
                var pos = 0
                while pos < count {
                    let lineStart = pos
                    while pos < count, bytes[pos] != 0x0A && bytes[pos] != 0x0D { pos += 1 }
                    let lineEnd = pos
                    var width = 0
                    var i = lineStart
                    while i < lineEnd {
                        let b = bytes[i]
                        let atEnd = i == lineEnd - 1
                        let needsEscape: Bool
                        if b == 0x20 || b == 0x09 {
                            needsEscape = atEnd
                        } else if b >= 33 && b <= 126 && b != 0x3D {
                            needsEscape = false
                        } else {
                            needsEscape = true
                        }
                        let tokenLen = needsEscape ? 3 : 1
                        if width + tokenLen > 75 && !(atEnd && width + tokenLen <= 76) {
                            out.append(0x3D)
                            out.append(0x0D)
                            out.append(0x0A)
                            width = 0
                        }
                        if needsEscape {
                            out.append(0x3D)
                            out.append(hex[Int(b >> 4)])
                            out.append(hex[Int(b & 0x0F)])
                        } else {
                            out.append(b)
                        }
                        width += tokenLen
                        i += 1
                    }
                    if pos < count {
                        if bytes[pos] == 0x0D, pos + 1 < count, bytes[pos + 1] == 0x0A {
                            pos += 2
                        } else {
                            pos += 1
                        }
                        out.append(0x0D)
                        out.append(0x0A)
                    }
                }
            }
            return String(decoding: out, as: UTF8.self)
        }
    }

    static func fold(name: String, value: String) -> String? {
        var out = ""
        var line = name + ":"
        for (i, word) in value.split(separator: " ", omittingEmptySubsequences: false).enumerated() {
            let w = String(word)
            if i == 0 && w.isEmpty { continue }
            if !w.isEmpty, line.utf8.count + 1 + w.utf8.count > 78 {
                out += line + "\r\n"
                line = ""
            }
            line += " " + w
            if line.utf8.count > 998 { return nil }
        }
        return out + line
    }

    static func isControl(_ u: Unicode.Scalar) -> Bool {
        u.value < 0x20 || u.value == 0x7F
    }

    static func containsControl(_ s: String) -> Bool {
        s.unicodeScalars.contains(where: isControl)
    }

    static func replacingControls(_ s: String) -> String {
        guard containsControl(s) else { return s }
        var out = String.UnicodeScalarView()
        for u in s.unicodeScalars { out.append(isControl(u) ? " " : u) }
        return String(out)
    }
}
