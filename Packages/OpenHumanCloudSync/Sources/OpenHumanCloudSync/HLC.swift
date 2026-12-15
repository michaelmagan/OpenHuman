import Foundation

public struct HLC: Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    public let millis: Int64
    public let counter: UInt32
    public let device: String

    public init(millis: Int64, counter: UInt32, device: String) {
        self.millis = millis
        self.counter = counter
        self.device = device
    }

    public init?(_ text: String) {
        let parts = text.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let millis = Int64(parts[0], radix: 16), millis >= 0,
              let counter = UInt32(parts[1], radix: 16), !parts[2].isEmpty else { return nil }
        self.init(millis: millis, counter: counter, device: String(parts[2]))
    }

    // Why: fixed-width hex keeps text order equal to clock order
    public var description: String {
        let safeMillis = UInt64(max(0, millis))
        if safeMillis <= 0xFFFF_FFFF_FFFF {
            let deviceUTF8 = device.utf8
            let total = 22 + deviceUTF8.count
            return String(unsafeUninitializedCapacity: total) { buffer in
                for index in 0..<12 {
                    let shift = (11 - index) * 4
                    buffer[index] = Self.hexDigits[Int((safeMillis >> shift) & 0x0F)]
                }
                buffer[12] = 0x2E // "."
                for index in 0..<8 {
                    let shift = (7 - index) * 4
                    buffer[13 + index] = Self.hexDigits[Int((counter >> shift) & 0x0F)]
                }
                buffer[21] = 0x2E // "."
                var cursor = 22
                for byte in deviceUTF8 {
                    buffer[cursor] = byte
                    cursor += 1
                }
                return total
            }
        }
        return Self.hex(safeMillis, width: 12) + "." + Self.hex(UInt64(counter), width: 8) + "." + device
    }

    var descriptionUTF8Count: Int {
        if millis >= 0, millis <= 0xFFFF_FFFF_FFFF {
            return 22 + device.utf8.count
        }
        return description.utf8.count
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    public static func < (lhs: HLC, rhs: HLC) -> Bool {
        (lhs.millis, lhs.counter, lhs.device) < (rhs.millis, rhs.counter, rhs.device)
    }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let value = HLC(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "malformed clock"))
        }
        self = value
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    private static func hex(_ value: UInt64, width: Int) -> String {
        let digits = String(value, radix: 16)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }
}

struct HLCClock {
    let device: String
    private(set) var last: HLC?

    init(device: String, last: HLC?) {
        self.device = device
        self.last = last
    }

    mutating func tick(now: Date) -> HLC {
        let physical = Self.millis(now)
        let next: HLC
        if let last, last.millis >= physical {
            next = last.counter == .max
                ? HLC(millis: last.millis + 1, counter: 0, device: device)
                : HLC(millis: last.millis, counter: last.counter + 1, device: device)
        } else {
            next = HLC(millis: physical, counter: 0, device: device)
        }
        last = next
        return next
    }

    mutating func observe(_ remote: HLC) {
        if let last, (remote.millis, remote.counter) <= (last.millis, last.counter) { return }
        last = HLC(millis: remote.millis, counter: remote.counter, device: device)
    }

    static func millis(_ date: Date) -> Int64 {
        let seconds = date.timeIntervalSince1970
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let scaled = (seconds * 1000).rounded(.down)
        guard scaled.isFinite else { return 0 }
        if scaled >= Double(Int64.max) { return Int64.max }
        return Int64(scaled)
    }
}
