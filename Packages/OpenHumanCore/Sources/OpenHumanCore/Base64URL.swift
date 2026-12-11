import Foundation

public enum Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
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
        let table = sextets
        var block: UInt32 = 0
        var pending = 0
        var written = 0
        for byte in input {
            let sextet = table[Int(byte)]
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
