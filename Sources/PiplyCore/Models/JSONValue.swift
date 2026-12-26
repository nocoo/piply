import Foundation

public enum JSONValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public var typeTag: String {
        switch self {
        case .null: return "null"
        case .bool: return "bool"
        case .int, .uint, .double: return "number"
        case .string: return "string"
        case .array: return "array"
        case .object: return "object"
        }
    }

    public func value(at path: [String]) -> JSONValue? {
        var current: JSONValue = self
        for segment in path {
            guard case let .object(dict) = current, let next = dict[segment] else {
                return nil
            }
            current = next
        }
        return current
    }

    public func double(at path: [String]) -> Double? {
        guard let val = value(at: path) else { return nil }
        switch val {
        case let .double(num): return num
        case let .int(num): return Double(num)
        case let .uint(num): return Double(num)
        default: return nil
        }
    }

    public func uint64(at path: [String]) -> UInt64? {
        guard let val = value(at: path) else { return nil }
        switch val {
        case let .uint(num): return num
        case let .int(num) where num >= 0: return UInt64(num)
        case let .double(num) where num >= 0 && num.rounded(.towardZero) == num: return UInt64(num)
        default: return nil
        }
    }

    public func int(at path: [String]) -> Int? {
        guard let val = value(at: path) else { return nil }
        switch val {
        case let .int(num): return Int(exactly: num)
        case let .uint(num): return Int(exactly: num)
        case let .double(num) where num.rounded(.towardZero) == num: return Int(exactly: num)
        default: return nil
        }
    }

    public func bool(at path: [String]) -> Bool? {
        guard case let .bool(flag) = value(at: path) else { return nil }
        return flag
    }

    public func string(at path: [String]) -> String? {
        guard let val = value(at: path) else { return nil }
        switch val {
        case let .string(text): return text
        case let .int(num): return String(num)
        case let .uint(num): return String(num)
        default: return nil
        }
    }

    public func stringArray(at path: [String]) -> [String]? {
        guard case let .array(items) = value(at: path) else { return nil }
        return items.compactMap { item -> String? in
            if case let .string(text) = item { return text }
            return nil
        }
    }

    public func array(at path: [String]) -> [JSONValue]? {
        guard case let .array(items) = value(at: path) else { return nil }
        return items
    }

    public func object(at path: [String]) -> [String: JSONValue]? {
        guard case let .object(dict) = value(at: path) else { return nil }
        return dict
    }

    /// Emits strictly sanitized schema metadata for diagnostic inspection.
    /// Approved root keys include structural type; unknown keys suppress all values and nested dynamic keys.
    public func safeSchemaMetadata(approvedRootKeys: Set<String>) -> SafeSchemaReport {
        guard case let .object(dict) = self else {
            return SafeSchemaReport(rootType: typeTag, fields: [])
        }
        let sortedKeys = dict.keys.sorted()
        var fields: [SafeFieldDescriptor] = []
        fields.reserveCapacity(sortedKeys.count)
        for key in sortedKeys {
            guard let child = dict[key] else { continue }
            let approved = approvedRootKeys.contains(key)
            let elementType: String?
            if case let .array(items) = child {
                elementType = items.first?.typeTag
            } else {
                elementType = nil
            }
            fields.append(SafeFieldDescriptor(
                path: key,
                valueType: child.typeTag,
                elementType: elementType,
                approved: approved
            ))
        }
        return SafeSchemaReport(rootType: "object", fields: fields)
    }
}

public struct SafeFieldDescriptor: Sendable, Codable, Equatable {
    public let path: String
    public let valueType: String
    public let elementType: String?
    public let approved: Bool

    public init(path: String, valueType: String, elementType: String? = nil, approved: Bool) {
        self.path = path
        self.valueType = valueType
        self.elementType = elementType
        self.approved = approved
    }
}

public struct SafeSchemaReport: Sendable, Codable, Equatable {
    public let rootType: String
    public let fields: [SafeFieldDescriptor]

    public init(rootType: String, fields: [SafeFieldDescriptor]) {
        self.rootType = rootType
        self.fields = fields
    }
}

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let flag = try? container.decode(Bool.self) {
            self = .bool(flag)
        } else if let signed = try? container.decode(Int64.self) {
            self = .int(signed)
        } else if let unsigned = try? container.decode(UInt64.self) {
            self = .uint(unsigned)
        } else if let num = try? container.decode(Double.self) {
            self = .double(num)
        } else if let text = try? container.decode(String.self) {
            self = .string(text)
        } else if let list = try? container.decode([JSONValue].self) {
            self = .array(list)
        } else if let dict = try? container.decode([String: JSONValue].self) {
            self = .object(dict)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case let .bool(flag):
            try container.encode(flag)
        case let .int(num):
            try container.encode(num)
        case let .uint(num):
            try container.encode(num)
        case let .double(num):
            try container.encode(num)
        case let .string(text):
            try container.encode(text)
        case let .array(list):
            try container.encode(list)
        case let .object(dict):
            try container.encode(dict)
        }
    }
}
