import Foundation

public enum CharsetDecoder {
    public static func decode(_ data: Data, declaredCharset: String?) -> (text: String, warning: String?) {
        guard let name = normalize(declaredCharset) else {
            return utf8OrWindows1252(data, reason: "charset:none declared")
        }
        if name == "utf-8" {
            return utf8OrWindows1252(data, reason: "charset:utf-8")
        }
        if name == "us-ascii" {
            guard data.contains(where: { $0 >= 0x80 }) else { return (windows1252(data), nil) }
            return utf8OrWindows1252(data, reason: "charset:us-ascii with 8-bit bytes")
        }
        if isSingleByte(name), let text = mislabeledUTF8(data), !capitalPairsUnderLabel(data, label: name) {
            return (text, "charset:\(name) with utf-8 bytes; used utf-8")
        }
        if name == "windows-1252" { return (windows1252(data), nil) }
        if let encoding = encoding(for: name) {
            if let text = String(data: data, encoding: encoding) { return (text, nil) }
            if let strict = strictSubset[name], let subset = self.encoding(for: strict),
               let text = String(data: data, encoding: subset) {
                return (text, "charset:\(name) did not decode; used \(strict)")
            }
            return (windows1252(data), "charset:\(name) did not decode; used windows-1252")
        }
        let r = utf8OrWindows1252(data, reason: "charset:unknown \(name)")
        return (r.text, r.warning ?? "charset:unknown \(name); used utf-8")
    }

    // Why: bytes under a single-byte label (nearly) always decode to something, so UTF-8 sent under one became "â€™"
    // or "ZaĹźĂłĹ", not an error. Natural single-byte text is essentially never valid multi-byte UTF-8 throughout.
    static func isSingleByte(_ name: String) -> Bool {
        ["iso-8859-", "iso8859-", "iso_8859-", "windows-125", "cp125", "koi8-"].contains { name.hasPrefix($0) }
    }

    // Why: an accented capital followed by another accented letter (iso-8859-2 "PÓŁ" is 50 D3 A3) can also be valid
    // UTF-8, here "Pӣ". The UTF-8 reading is rejected when a two-byte sequence decodes past Latin Extended-B (IPA,
    // Greek, Cyrillic and on), sits next to an ASCII letter, and both of its bytes are letters under the label: real
    // UTF-8 rarely puts such a letter inside a Latin word, and real Cyrillic or Greek UTF-8 has a C1 byte under
    // iso-8859-x for most letters. Characters up to U+024F (Polish, Czech, Western accents) never count.
    static func capitalPairsUnderLabel(_ data: Data, label: String) -> Bool {
        let bytes = Array(withoutByteOrderMark(data))
        func isASCIILetter(_ index: Int) -> Bool {
            guard bytes.indices.contains(index) else { return false }
            let b = bytes[index] | 0x20
            return b >= 0x61 && b <= 0x7A
        }
        func isLetterUnderLabel(_ byte: UInt8) -> Bool {
            let text = label == "windows-1252" ? windows1252(Data([byte])) : encoding(for: label).flatMap {
                String(data: Data([byte]), encoding: $0)
            }
            return text?.unicodeScalars.first?.properties.isAlphabetic == true
        }
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            switch b {
            case 0xC2...0xDF where i + 1 < bytes.count:
                let scalar = (UInt32(b & 0x1F) << 6) | UInt32(bytes[i + 1] & 0x3F)
                if scalar >= 0x250, isASCIILetter(i - 1) || isASCIILetter(i + 2),
                   isLetterUnderLabel(b), isLetterUnderLabel(bytes[i + 1]) {
                    return true
                }
                i += 2
            case 0xE0...0xEF: i += 3
            case 0xF0...0xF4: i += 4
            default: i += 1
            }
        }
        return false
    }

    private static let quoteTrimSet = CharacterSet(charactersIn: "\"'")

    // Labels follow the WHATWG Encoding Standard where it differs from the IANA name: every browser decodes
    // iso-8859-1 and us-ascii as windows-1252, iso-8859-9 as windows-1254, tis-620 as windows-874, and euc-kr as
    // its superset windows-949. us-ascii keeps its own name so 8-bit bytes under it can still be reported.
    private static let aliases: [String: String] = {
        var table: [String: String] = [:]
        func map(_ labels: [String], to name: String) { for label in labels { table[label] = name } }
        map(["iso-8859-1", "iso8859-1", "iso88591", "iso_8859-1", "iso_8859-1:1987", "latin1", "latin-1", "l1",
             "cp819", "ibm819", "csisolatin1", "iso-ir-100", "cp1252", "x-cp1252"], to: "windows-1252")
        map(["ascii", "ansi_x3.4-1968"], to: "us-ascii")
        map(["iso-8859-15", "iso8859-15", "iso885915", "iso_8859-15", "latin9", "latin-9", "l9", "csisolatin9"],
            to: "iso-8859-15")
        map(["iso-8859-9", "iso8859-9", "iso88599", "iso_8859-9", "iso_8859-9:1989", "latin5", "l5", "csisolatin5",
             "iso-ir-148", "cp1254", "x-cp1254"], to: "windows-1254")
        map(["iso-8859-11", "iso8859-11", "iso885911", "tis-620", "dos-874"], to: "windows-874")
        map(["ks_c_5601-1987", "ks_c_5601-1989", "ksc5601", "ksc_5601", "csksc56011987", "cseuckr", "iso-ir-149",
             "korean", "windows-949", "cp949"], to: "euc-kr")
        map(["gb2312", "gbk", "x-gbk", "csgb2312", "chinese", "iso-ir-58"], to: "gb18030")
        map(["x-sjis", "sjis"], to: "shift_jis")
        map(["utf8", "unicode-1-1-utf-8"], to: "utf-8")
        map(["mac-roman"], to: "macintosh")
        return table
    }()
    private static let encodingTable: [String: String.Encoding] = [
        "utf-8": .utf8, "utf-16": .utf16, "utf-16le": .utf16LittleEndian, "utf-16be": .utf16BigEndian,
        "utf-32": .utf32, "us-ascii": .ascii, "iso-8859-2": .isoLatin2,
        "windows-1250": .windowsCP1250, "windows-1251": .windowsCP1251, "windows-1252": .windowsCP1252,
        "windows-1253": .windowsCP1253, "windows-1254": .windowsCP1254, "shift_jis": .shiftJIS,
        "euc-jp": .japaneseEUC, "iso-2022-jp": .iso2022JP, "macintosh": .macOSRoman,
    ]
    // Why: Foundation rejects the bytes these supersets leave undefined; the ISO set they extend maps every byte
    private static let strictSubset: [String: String] = ["windows-1254": "iso-8859-9", "windows-874": "iso-8859-11"]
    // Why: Korean mail labelled euc-kr or ks_c_5601-1987 is usually windows-949, whose extra syllables strict EUC-KR rejects
    private static let platformNames: [String: String] = ["euc-kr": "cp949"]

    // The whole part must be strict UTF-8 with no C1 control. In genuine Western text an accented letter is followed by
    // a letter, space or digit, which breaks UTF-8; only runs of pairs such as "Ã©" (usually old mojibake) still pass.
    static func mislabeledUTF8(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        var hasHighByte = false
        var input = data.makeIterator()
        var codec = UTF8()
        while true {
            switch codec.decode(&input) {
            case .scalarValue(let scalar):
                let v = scalar.value
                if v >= 0x80 {
                    hasHighByte = true
                    if v <= 0x9F { return nil }
                }
            case .emptyInput:
                guard hasHighByte else { return nil }
                return String(decoding: withoutByteOrderMark(data), as: UTF8.self)
            case .error:
                return nil
            }
        }
    }

    // Text labelled UTF-8, or with no usable label, is read as UTF-8; invalid bytes become U+FFFD. The whole part is
    // read as windows-1252 instead only when not one multi-byte UTF-8 sequence in it is valid: then every 8-bit byte
    // is a lone Western character (as in "caf\xE9"), the part is not UTF-8 at all, and replacing each of them would
    // lose every accent. One valid sequence shows the sender wrote UTF-8, so a stray byte (a Latin-1 merge field, a
    // cut-off character) costs only that byte rather than turning every other character into "â€™".
    static func utf8OrWindows1252(_ data: Data, reason: String) -> (text: String, warning: String?) {
        if let text = String(data: data, encoding: .utf8) { return (text, nil) }
        var multiByte = false
        var input = data.makeIterator()
        var codec = UTF8()
        scan: while true {
            switch codec.decode(&input) {
            case .scalarValue(let scalar):
                if scalar.value >= 0x80 { multiByte = true; break scan }
            case .emptyInput:
                break scan
            case .error:
                continue
            }
        }
        if multiByte {
            return (String(decoding: withoutByteOrderMark(data), as: UTF8.self),
                    "\(reason); invalid utf-8 bytes replaced")
        }
        return (windows1252(data), "\(reason); not utf-8, used windows-1252")
    }

    private static func withoutByteOrderMark(_ data: Data) -> Data.SubSequence {
        data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data[...]
    }

    // WHATWG windows-1252: 0x80-0x9F are the cp1252 punctuation, the five bytes cp1252 leaves undefined keep their C1
    // code points, and every other byte is its Latin-1 code point. Total, so it never fails and never needs a fallback.
    private static let windows1252High: [UInt32] = [
        0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
        0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
    ]

    static func windows1252(_ data: Data) -> String {
        guard data.contains(where: { $0 >= 0x80 }) else { return String(decoding: data, as: UTF8.self) }
        var utf8: [UInt8] = []
        utf8.reserveCapacity(data.count + data.count / 4)
        for byte in data {
            if byte < 0x80 { utf8.append(byte); continue }
            let value = byte < 0xA0 ? windows1252High[Int(byte) - 0x80] : UInt32(byte)
            UTF8.encode(Unicode.Scalar(value)!) { utf8.append($0) }
        }
        return String(decoding: utf8, as: UTF8.self)
    }

    static func normalize(_ raw: String?) -> String? {
        guard var name = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !name.isEmpty else { return nil }
        name = name.trimmingCharacters(in: quoteTrimSet)
        if let star = name.firstIndex(of: "*") { name = String(name[..<star]) }
        return aliases[name] ?? name
    }

    static func encoding(for name: String) -> String.Encoding? {
        if let known = encodingTable[name] { return known }
        #if canImport(Darwin)
        let cf = CFStringConvertIANACharSetNameToEncoding((platformNames[name] ?? name) as CFString)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
        #else
        return nil
        #endif
    }
}
