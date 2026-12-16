import Foundation

public enum Base64URL {
    private static let encodeTable: [UInt8] = Array(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8
    )

    public static func encode(_ data: Data) -> String {
        let count = data.count
        guard count > 0 else { return "" }
        let full = count / 3
        let rem = count % 3
        let outCount = full * 4 + (rem == 0 ? 0 : rem + 1)
        return String(unsafeUninitializedCapacity: outCount) { out in
            var written = 0
            data.withUnsafeBytes { raw in
                encodeTable.withUnsafeBufferPointer { table in
                    guard let src = raw.bindMemory(to: UInt8.self).baseAddress,
                          let dst = out.baseAddress,
                          let tbl = table.baseAddress else { return }
                    var si = 0
                    var di = 0
                    let limit = full * 3
                    while si < limit {
                        let b0 = src[si]
                        let b1 = src[si + 1]
                        let b2 = src[si + 2]
                        dst[di] = tbl[Int(b0 >> 2)]
                        dst[di + 1] = tbl[Int(((b0 & 0x03) << 4) | (b1 >> 4))]
                        dst[di + 2] = tbl[Int(((b1 & 0x0F) << 2) | (b2 >> 6))]
                        dst[di + 3] = tbl[Int(b2 & 0x3F)]
                        si += 3
                        di += 4
                    }
                    if rem == 1 {
                        let b0 = src[si]
                        dst[di] = tbl[Int(b0 >> 2)]
                        dst[di + 1] = tbl[Int((b0 & 0x03) << 4)]
                    } else if rem == 2 {
                        let b0 = src[si]
                        let b1 = src[si + 1]
                        dst[di] = tbl[Int(b0 >> 2)]
                        dst[di + 1] = tbl[Int(((b0 & 0x03) << 4) | (b1 >> 4))]
                        dst[di + 2] = tbl[Int((b1 & 0x0F) << 2)]
                    }
                    written = outCount
                }
            }
            return written
        }
    }

    /// Accepts both base64 alphabets, skips ASCII whitespace, and ignores everything after the first "=".
    /// Non-ASCII whitespace before padding is invalid.
    public static func decode(_ string: String) -> Data? {
        if let decoded = string.utf8.withContiguousStorageIfAvailable(decodeBytes) {
            return decoded
        }
        return Array(string.utf8).withUnsafeBufferPointer(decodeBytes)
    }

    /// Returns the decoded length without allocating a byte buffer, or nil for invalid input.
    public static func decodedCount(_ string: String) -> Int? {
        let utf8 = string.utf8
        if let count = utf8.withContiguousStorageIfAvailable({ scan($0, into: nil) }) {
            return count
        }
        return scan(utf8, into: nil)
    }

    private static let padding: UInt8 = 0xfd
    private static let whitespace: UInt8 = 0xfe
    private static let sextets: [UInt8] = {
        var table = [UInt8](repeating: 0xff, count: 256)
        for (index, byte) in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8.enumerated() {
            table[Int(byte)] = UInt8(index)
        }
        table[Int(UInt8(ascii: "-"))] = 62
        table[Int(UInt8(ascii: "_"))] = 63
        table[Int(UInt8(ascii: "="))] = padding
        for byte in [0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x20] {
            table[byte] = whitespace
        }
        return table
    }()

    private static func decodeBytes(_ input: UnsafeBufferPointer<UInt8>) -> Data? {
        let capacity = input.count / 4 * 3 + input.count % 4 * 3 / 4
        var data = Data(count: capacity)
        let count = data.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
            scan(input, into: output.bindMemory(to: UInt8.self).baseAddress)
        }
        guard let count else { return nil }
        if count < data.count { data.count = count }
        return data
    }

    private static func scan<Bytes: Sequence>(_ input: Bytes, into output: UnsafeMutablePointer<UInt8>?) -> Int?
        where Bytes.Element == UInt8 {
        sextets.withUnsafeBufferPointer { table in
            guard let tbl = table.baseAddress else { return nil }
            var block: UInt32 = 0
            var pending = 0
            var written = 0
            for byte in input {
                let sextet = tbl[Int(byte)]
                if sextet >= 64 {
                    if sextet == padding { break }
                    if sextet == whitespace { continue }
                    return nil
                }
                block = (block << 6) | UInt32(sextet)
                pending += 1
                if pending == 4 {
                    if let output {
                        output[written] = UInt8(truncatingIfNeeded: block >> 16)
                        output[written + 1] = UInt8(truncatingIfNeeded: block >> 8)
                        output[written + 2] = UInt8(truncatingIfNeeded: block)
                    }
                    written += 3
                    pending = 0
                    block = 0
                }
            }
            switch pending {
            case 1:
                return nil
            case 2:
                output?[written] = UInt8(truncatingIfNeeded: block >> 4)
                return written + 1
            case 3:
                output?[written] = UInt8(truncatingIfNeeded: block >> 10)
                output?[written + 1] = UInt8(truncatingIfNeeded: block >> 2)
                return written + 2
            default:
                return written
            }
        }
    }
}
