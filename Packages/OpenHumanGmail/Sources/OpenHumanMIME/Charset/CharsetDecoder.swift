import Foundation

public enum CharsetDecoder {
    public static func decode(_ data: Data, declaredCharset: String?) -> (text: String, warning: String?) {
        let name = normalize(declaredCharset)
        if let name {
            if name == "us-ascii", data.contains(where: { $0 >= 0x80 }) {
                if let text = String(data: data, encoding: .utf8) { return (text, nil) }
                return fallback(data, "charset:us-ascii with 8-bit bytes")
            }
            if westernSingleByte.contains(name), let text = mislabeledUTF8(data) {
                return (text, "charset:\(name) with utf-8 bytes; used utf-8")
            }
            if let encoding = encoding(for: name) {
                if let text = String(data: data, encoding: encoding) { return (text, nil) }
                return fallback(data, "charset:\(name) did not decode")
            }
            if let text = String(data: data, encoding: .utf8) {
                return (text, "charset:unknown \(name); used utf-8")
            }
            return fallback(data, "charset:unknown \(name)")
        }
        if let text = String(data: data, encoding: .utf8) { return (text, nil) }
        return fallback(data, "charset:none declared")
    }

    // Why: bytes under these labels always decode to something, so UTF-8 sent under them became "â€™", not an error
    static let westernSingleByte: Set<String> = ["iso-8859-1", "windows-1252", "iso-8859-15"]

    private static let quoteTrimSet = CharacterSet(charactersIn: "\"'")
    private static let aliases: [String: String] = [
        "latin1": "iso-8859-1", "latin-1": "iso-8859-1", "iso8859-1": "iso-8859-1", "iso_8859-1": "iso-8859-1",
        "latin9": "iso-8859-15", "latin-9": "iso-8859-15", "iso8859-15": "iso-8859-15", "iso_8859-15": "iso-8859-15",
        "cp1252": "windows-1252", "x-cp1252": "windows-1252", "utf8": "utf-8",
        "ks_c_5601-1987": "euc-kr", "gb2312": "gb18030", "x-sjis": "shift_jis", "sjis": "shift_jis",
        "ascii": "us-ascii", "ansi_x3.4-1968": "us-ascii", "mac-roman": "macintosh",
    ]
    private static let encodingTable: [String: String.Encoding] = [
        "utf-8": .utf8, "utf-16": .utf16, "utf-16le": .utf16LittleEndian, "utf-16be": .utf16BigEndian,
        "utf-32": .utf32, "us-ascii": .ascii, "iso-8859-1": .isoLatin1, "iso-8859-2": .isoLatin2,
        "windows-1250": .windowsCP1250, "windows-1251": .windowsCP1251, "windows-1252": .windowsCP1252,
        "windows-1253": .windowsCP1253, "windows-1254": .windowsCP1254, "shift_jis": .shiftJIS,
        "euc-jp": .japaneseEUC, "iso-2022-jp": .iso2022JP, "macintosh": .macOSRoman,
    ]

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
                let body = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data[...]
                return String(decoding: body, as: UTF8.self)
            case .error:
                return nil
            }
        }
    }

    private static func fallback(_ data: Data, _ reason: String) -> (String, String?) {
        if let text = String(data: data, encoding: .windowsCP1252) { return (text, "\(reason); used windows-1252") }
        if let text = String(data: data, encoding: .isoLatin1) { return (text, "\(reason); used iso-8859-1") }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: data.map { Unicode.Scalar($0) })
        return (String(scalars), "\(reason); used iso-8859-1")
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
        let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
        #else
        return nil
        #endif
    }
}
