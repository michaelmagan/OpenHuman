import Foundation
import OpenHumanCloudSync

/// Any JSON value a store setting may hold. Decoding never fails for valid JSON, so a setting is readable whatever
/// shape its owner gave it.
enum SettingJSON: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([SettingJSON])
    case object([String: SettingJSON])

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let value = try? container.decode(Bool.self) { self = .bool(value); return }
        if let value = try? container.decode(Int64.self) { self = .int(value); return }
        if let value = try? container.decode(Double.self) { self = .double(value); return }
        if let value = try? container.decode(String.self) { self = .string(value); return }
        if let value = try? container.decode([SettingJSON].self) { self = .array(value); return }
        self = .object(try container.decode([String: SettingJSON].self))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    var cloudValue: CloudValue {
        switch self {
        case .null: return .null
        case .bool(let value): return .bool(value)
        case .int(let value): return .int(value)
        case .double(let value): return .double(value)
        case .string(let value): return .string(value)
        case .array(let value): return .array(value.map(\.cloudValue))
        case .object(let value): return .object(value.mapValues(\.cloudValue))
        }
    }

    init(_ value: CloudValue) {
        switch value {
        case .null: self = .null
        case .bool(let value): self = .bool(value)
        case .int(let value): self = .int(value)
        case .double(let value): self = .double(value)
        case .string(let value): self = .string(value)
        case .data(let value): self = .string(value.base64EncodedString())
        case .array(let value): self = .array(value.map(SettingJSON.init))
        case .object(let value): self = .object(value.mapValues(SettingJSON.init))
        }
    }
}
