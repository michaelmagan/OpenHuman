import Foundation
import Synchronization
#if canImport(os)
import os
#endif

public struct Log: Sendable {
    public enum Category: String, Sendable, CaseIterable {
        case sync, queue, scheduler, gmail, oauth, store, cli, app, ai, links
        case calendar
        case keychain
    }

    public let category: Category

    #if canImport(os)
    private let logger: Logger
    #endif

    public init(_ category: Category) {
        self.category = category
        #if canImport(os)
        logger = Logger(subsystem: OHIdentifiers.logSubsystem, category: category.rawValue)
        #endif
    }

    public func debug(_ message: @autoclosure () -> String) { emit(.debug, message()) }
    public func info(_ message: @autoclosure () -> String) { emit(.info, message()) }
    public func notice(_ message: @autoclosure () -> String) { emit(.notice, message()) }
    public func error(_ message: @autoclosure () -> String) { emit(.error, message()) }

    private enum Level: String { case debug, info, notice, error }

    private func emit(_ level: Level, _ message: String) {
        let text = Log.redact(message)
        if let mirror = Log.mirror.withLock({ $0 }) {
            mirror.value(Record(date: Date(), category: category, level: level.rawValue, message: text))
        }
        #if canImport(os)
        switch level {
        case .debug: logger.debug("\(text, privacy: .public)")
        case .info: logger.info("\(text, privacy: .public)")
        case .notice: logger.notice("\(text, privacy: .public)")
        case .error: logger.error("\(text, privacy: .public)")
        }
        #else
        guard level != .debug else { return }
        let line = "[\(OHIdentifiers.logSubsystem):\(category.rawValue)] \(level.rawValue): \(text)\n"
        FileHandle.standardError.write(Data(line.utf8))
        #endif
    }

    public struct Record: Sendable, Hashable {
        public let date: Date
        public let category: Category
        public let level: String
        public let message: String

        public init(date: Date, category: Category, level: String, message: String) {
            self.date = date
            self.category = category
            self.level = level
            self.message = message
        }
    }

    private static let mirror = Mutex<SendableBox<@Sendable (Record) -> Void>?>(nil)

    public static func setMirror(_ sink: (@Sendable (Record) -> Void)?) {
        let box = sink.map { SendableBox($0) }
        mirror.withLock { $0 = box }
    }

    private static let tokenPrefixes = ["ya29.", "1//", "Bearer "]

    public static func redact(_ text: String) -> String {
        guard containsTokenPrefix(text) else { return redactingAddresses(text) }
        return redactingAddresses(redactingTokens(text))
    }

    static func redactingTokens(_ text: String) -> String {
        let prefixes = tokenPrefixes
        var out = ""
        var index = text.startIndex
        outer: while index < text.endIndex {
            for prefix in prefixes where text[index...].hasPrefix(prefix) {
                var end = text.index(index, offsetBy: prefix.count)
                while end < text.endIndex, isTokenCharacter(text[end]) { end = text.index(after: end) }
                if end > text.index(index, offsetBy: prefix.count) {
                    out += prefix == "Bearer " ? "Bearer <redacted>" : "<redacted>"
                    index = end
                    continue outer
                }
            }
            out.append(text[index])
            index = text.index(after: index)
        }
        return out
    }

    /// True when the UTF-8 bytes of `text` contain any token prefix. The prefixes are ASCII, so every
    /// match the per-character scan in `redactingTokens` can find is also a byte match here.
    static func containsTokenPrefix(_ text: String) -> Bool {
        var text = text
        return text.withUTF8 { bytes in
            let count = bytes.count
            var i = 0
            while i < count {
                switch bytes[i] {
                case 0x79: // "ya29."
                    if i + 4 < count,
                       bytes[i + 1] == 0x61, bytes[i + 2] == 0x32, bytes[i + 3] == 0x39, bytes[i + 4] == 0x2E {
                        return true
                    }
                case 0x31: // "1//"
                    if i + 2 < count, bytes[i + 1] == 0x2F, bytes[i + 2] == 0x2F {
                        return true
                    }
                case 0x42: // "Bearer "
                    if i + 6 < count,
                       bytes[i + 1] == 0x65, bytes[i + 2] == 0x61, bytes[i + 3] == 0x72,
                       bytes[i + 4] == 0x65, bytes[i + 5] == 0x72, bytes[i + 6] == 0x20 {
                        return true
                    }
                default:
                    break
                }
                i += 1
            }
            return false
        }
    }

    private static let emailPlaceholderBytes: [UInt8] = Array("<email>".utf8)

    static func redactingAddresses(_ text: String) -> String {
        var mutable = text
        let scan = mutable.withUTF8 { bytes -> (found: Bool, ascii: Bool) in
            let count = bytes.count
            var found = false
            var ascii = true
            var i = 0
            while i < count {
                let b = bytes[i]
                if b >= 0x80 {
                    ascii = false
                } else if !found {
                    if b == 0x40 {
                        found = true
                    } else if b == 0x25, i + 2 < count, bytes[i + 1] == 0x34, bytes[i + 2] == 0x30 {
                        found = true
                    }
                }
                i += 1
            }
            return (found, ascii)
        }
        guard scan.found else { return text }
        if scan.ascii {
            return mutable.withUTF8 { bytes in
                let count = bytes.count
                var out: [UInt8] = []
                out.reserveCapacity(count)
                var copied = 0
                var i = 0
                while i < count {
                    let b = bytes[i]
                    let separator = b == 0x40 ? 1
                        : (b == 0x25 && i + 2 < count && bytes[i + 1] == 0x34 && bytes[i + 2] == 0x30) ? 3 : 0
                    guard separator > 0 else {
                        i += 1
                        continue
                    }
                    var start = i
                    while start > copied, isAddressByte(bytes[start - 1], local: true) { start -= 1 }
                    var end = i + separator
                    var hostHasDot = false
                    while end < count, isAddressByte(bytes[end], local: false) { end += 1 }
                    while end > i + separator, bytes[end - 1] == 0x2E || bytes[end - 1] == 0x2D { end -= 1 }
                    let hostStart = i + separator
                    if start < i, hostStart < end, bytes[hostStart] != 0x2E {
                        var j = hostStart
                        while j < end {
                            if bytes[j] == 0x2E { hostHasDot = true; break }
                            j += 1
                        }
                    }
                    if hostHasDot {
                        out.append(contentsOf: bytes[copied..<start])
                        out.append(contentsOf: emailPlaceholderBytes)
                        copied = end
                        i = end
                    } else {
                        i += separator
                    }
                }
                if copied == 0 { return text }
                out.append(contentsOf: bytes[copied..<count])
                return String(decoding: out, as: UTF8.self)
            }
        }
        let chars = Array(text)
        var out = ""
        var copied = 0
        var i = 0
        while i < chars.count {
            let separator = chars[i] == "@" ? 1
                : (chars[i] == "%" && i + 2 < chars.count && chars[i + 1] == "4" && chars[i + 2] == "0") ? 3 : 0
            guard separator > 0 else {
                i += 1
                continue
            }
            var start = i
            while start > copied, isAddressCharacter(chars[start - 1], local: true) { start -= 1 }
            var end = i + separator
            while end < chars.count, isAddressCharacter(chars[end], local: false) { end += 1 }
            while end > i + separator, chars[end - 1] == "." || chars[end - 1] == "-" { end -= 1 }
            let host = chars[(i + separator)..<end]
            if start < i, host.contains("."), host.first != "." {
                out += String(chars[copied..<start]) + "<email>"
                copied = end
                i = end
            } else {
                i += separator
            }
        }
        out += String(chars[copied...])
        return out
    }

    private static func isAddressByte(_ v: UInt8, local: Bool) -> Bool {
        switch v {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."), UInt8(ascii: "-"):
            return true
        case UInt8(ascii: "_"), UInt8(ascii: "%"), UInt8(ascii: "+"):
            return local
        default:
            return false
        }
    }

    private static func isAddressCharacter(_ c: Character, local: Bool) -> Bool {
        guard c.isASCII, let v = c.asciiValue else { return false }
        return isAddressByte(v, local: local)
    }

    private static func isTokenByte(_ v: UInt8) -> Bool {
        switch v {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "~"),
             UInt8(ascii: "+"), UInt8(ascii: "/"), UInt8(ascii: "="):
            return true
        default:
            return false
        }
    }

    private static func isTokenCharacter(_ c: Character) -> Bool {
        guard c.isASCII, let v = c.asciiValue else { return false }
        return isTokenByte(v)
    }
}
