import Foundation
import Synchronization

enum JSONCodecs {
    private static let maxPoolSize = 8

    private final class Box<Value>: @unchecked Sendable {
        let value: Value
        init(_ value: Value) { self.value = value }
    }

    private static let decoders = Mutex<[Box<JSONDecoder>]>([])
    private static let sortedEncoders = Mutex<[Box<JSONEncoder>]>([])

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let box = decoders.withLock { $0.popLast() } ?? Box(JSONDecoder())
        defer {
            decoders.withLock { pool in
                if pool.count < maxPoolSize { pool.append(box) }
            }
        }
        return try box.value.decode(type, from: data)
    }

    static func encodeSorted<T: Encodable>(_ value: T) throws -> Data {
        let box = sortedEncoders.withLock { $0.popLast() } ?? {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return Box(encoder)
        }()
        defer {
            sortedEncoders.withLock { pool in
                if pool.count < maxPoolSize { pool.append(box) }
            }
        }
        return try box.value.encode(value)
    }
}
