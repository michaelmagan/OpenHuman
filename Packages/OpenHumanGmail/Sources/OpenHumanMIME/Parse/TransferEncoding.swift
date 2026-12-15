import Foundation

enum TransferEncoding {
    private static let base64Pad: UInt8 = 64
    private static let base64Skip: UInt8 = 255
    private static let base64Table: [UInt8] = {
        var table = [UInt8](repeating: base64Skip, count: 256)
        for (i, b) in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8.enumerated() {
            table[Int(b)] = UInt8(i)
        }
        table[Int(UInt8(ascii: "-"))] = 62
        table[Int(UInt8(ascii: "_"))] = 63
        table[Int(UInt8(ascii: "="))] = base64Pad
        return table
    }()

    private static let hexTable: [UInt8] = {
        var table = [UInt8](repeating: 0xFF, count: 256)
        for b in UInt8(ascii: "0")...UInt8(ascii: "9") { table[Int(b)] = b - UInt8(ascii: "0") }
        for b in UInt8(ascii: "A")...UInt8(ascii: "F") { table[Int(b)] = b - UInt8(ascii: "A") + 10 }
        for b in UInt8(ascii: "a")...UInt8(ascii: "f") { table[Int(b)] = b - UInt8(ascii: "a") + 10 }
        return table
    }()

    static func decode(_ bytes: ArraySlice<UInt8>, encoding: String?) -> Data {
        bytes.withUnsafeBufferPointer { decode($0, encoding: encoding) }
    }

    static func decode(_ bytes: UnsafeBufferPointer<UInt8>, encoding: String?) -> Data {
        switch encoding?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "base64": return base64(bytes)
        case "quoted-printable": return quotedPrintable(bytes)
        default:
            guard let base = bytes.baseAddress, bytes.count > 0 else { return Data() }
            return Data(bytes: base, count: bytes.count)
        }
    }

    static func base64(_ bytes: ArraySlice<UInt8>) -> Data {
        bytes.withUnsafeBufferPointer { base64($0) }
    }

    static func base64(_ bytes: UnsafeBufferPointer<UInt8>) -> Data {
        guard let src = bytes.baseAddress, bytes.count > 0 else { return Data() }
        let capacity = bytes.count / 4 * 3 + 3
        var data = Data(count: capacity)
        let written = data.withUnsafeMutableBytes { rawOut -> Int in
            guard let dst = rawOut.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return base64Table.withUnsafeBufferPointer { table in
                guard let tbl = table.baseAddress else { return 0 }
                var acc: UInt32 = 0
                var bits = 0
                var outIndex = 0
                let count = bytes.count
                var i = 0
                while i < count {
                    let v = tbl[Int(src[i])]
                    i += 1
                    if v >= 64 {
                        if v == base64Pad {
                            bits = 0
                            acc = 0
                        }
                        continue
                    }
                    acc = (acc << 6) | UInt32(v)
                    bits += 6
                    if bits >= 8 {
                        bits -= 8
                        dst[outIndex] = UInt8((acc >> UInt32(bits)) & 0xFF)
                        outIndex += 1
                        acc &= (1 << UInt32(bits)) - 1
                    }
                }
                return outIndex
            }
        }
        if written < data.count { data.count = written }
        return data
    }

    static func quotedPrintable(_ bytes: ArraySlice<UInt8>) -> Data {
        bytes.withUnsafeBufferPointer { quotedPrintable($0) }
    }

    static func quotedPrintable(_ bytes: UnsafeBufferPointer<UInt8>) -> Data {
        guard let src = bytes.baseAddress, bytes.count > 0 else { return Data() }
        let count = bytes.count
        var data = Data(count: count)
        let written = data.withUnsafeMutableBytes { rawOut -> Int in
            guard let dst = rawOut.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return hexTable.withUnsafeBufferPointer { hexBuf in
                guard let hex = hexBuf.baseAddress else { return 0 }
                var i = 0
                var outIndex = 0
                var protected = 0
                while i < count {
                    let c = src[i]
                    if c == UInt8(ascii: "=") {
                        var j = i + 1
                        while j < count, src[j] == 0x20 || src[j] == 0x09 { j += 1 }
                        if j < count, src[j] == 0x0D || src[j] == 0x0A {
                            if src[j] == 0x0D, j + 1 < count, src[j + 1] == 0x0A { j += 1 }
                            i = j + 1
                            continue
                        }
                        if i + 2 < count {
                            let h = hex[Int(src[i + 1])]
                            let l = hex[Int(src[i + 2])]
                            if h != 0xFF && l != 0xFF {
                                dst[outIndex] = (h << 4) | l
                                outIndex += 1
                                protected = outIndex
                                i += 3
                                continue
                            }
                        }
                        if j >= count { i = j; continue }
                        dst[outIndex] = c
                        outIndex += 1
                        i += 1
                    } else if c == 0x0D || c == 0x0A {
                        while outIndex > protected, dst[outIndex - 1] == 0x20 || dst[outIndex - 1] == 0x09 {
                            outIndex -= 1
                        }
                        dst[outIndex] = c
                        outIndex += 1
                        i += 1
                    } else {
                        dst[outIndex] = c
                        outIndex += 1
                        i += 1
                    }
                }
                return outIndex
            }
        }
        if written < data.count { data.count = written }
        return data
    }
}
