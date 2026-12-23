import Foundation

/// JSON payloads stay independent of JSON-RPC and the provider transport.
enum JSONValue: Sendable, Equatable, Codable, ExpressibleByDictionaryLiteral, ExpressibleByArrayLiteral,
    ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral
{
    case array([Self])
    case bool(Bool)
    case null
    case number(Double)
    case object([String: Self])
    case string(String)

    init(dictionaryLiteral elements: (String, Self)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
    init(arrayLiteral elements: Self...) { self = .array(elements) }
    init(stringLiteral value: String) { self = .string(value) }
    init(integerLiteral value: Int) { self = .number(Double(value)) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(_ value: Int) { self = .number(Double(value)) }
    init(_ value: String) { self = .string(value) }
    init(_ value: Bool) { self = .bool(value) }
    init(_ value: [String]) { self = .array(value.map(Self.string)) }
    /// Distinguish JSON numbers and booleans and preserve explicit nulls.
    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([Self].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: Self].self))
        }
    }
    /// Encode only JSON primitives and collections.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .array(let array): try container.encode(array)
        case .bool(let value): try container.encode(value)
        case .null: try container.encodeNil()
        case .number(let value): try container.encode(value)
        case .object(let object): try container.encode(object)
        case .string(let value): try container.encode(value)
        }
    }
    var object: [String: Self] {
        if case .object(let value) = self { return value }
        return [:]
    }
    var array: [Self] {
        if case .array(let value) = self { return value }
        return []
    }
    var string: String? {
        if case .string(let value) = self { return value }
        return nil
    }
    var text: String { string ?? "" }
    var strings: [String] { array.compactMap(\.string) }
    var integer: Int? {
        if case .number(let value) = self { return Int(exactly: value) }
        return nil
    }
    var enabled: Bool { self == true }
    var isArray: Bool {
        if case .array = self { return true }
        return false
    }
    var isObject: Bool {
        if case .object = self { return true }
        return false
    }
    var isBool: Bool {
        if case .bool = self { return true }
        return false
    }
    subscript(_ key: String) -> Self {
        get { object[key] ?? .null }
        set {
            var updated = object
            updated[key] = newValue
            self = .object(updated)
        }
    }
    /// Distinguish unmanaged keys from explicit null clears.
    func has(_ key: String) -> Bool { object[key] != nil }
    /// Project only fields explicitly selected for the public contract.
    func only(_ keys: [String]) -> Self { .object(object.filter { keys.contains($0.key) }) }
    /// Remove sensitive or unrelated fields.
    func excluding(_ keys: [String]) -> Self { .object(object.filter { !keys.contains($0.key) }) }
    /// Overlay fields while keeping unmanaged keys.
    func adding(_ values: Self) -> Self { .object(object.merging(values.object, uniquingKeysWith: { _, new in new })) }
    /// Use stable key order and unescaped slashes for operation identities.
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
    /// Serialize an MCP text representation.
    func serialized() throws -> String { try String(decoding: encoded(), as: UTF8.self) }
    /// Convert Codable values at the SDK boundary.
    static func from(_ value: some Encodable) throws -> Self {
        try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(value))
    }
    /// Reject duplicate object members, trailing commas and excessive depth before decoding.
    static func parse(_ data: Data) throws -> Self {
        let data = data.startIndex == 0 ? data : Data(data)
        let invalid = ServerError("invalidJson", "Use strict UTF-8 JSON with unique keys.")
        guard String(data: data, encoding: .utf8) != nil, !data.starts(with: [239, 187, 191]) else { throw invalid }
        var stack: [Set<String>] = []
        var index = 0
        var previous: UInt8 = 0
        while index < data.count {
            let byte = data[index]
            if [9, 10, 13, 32].contains(byte) {
                index += 1
                continue
            }
            if byte == 123 || byte == 91 {
                guard stack.count < 64 else { throw invalid }
                stack.append([])
            } else if byte == 125 || byte == 93 {
                guard previous != 44, !stack.isEmpty else { throw invalid }
                stack.removeLast()
            } else if byte == 34 {
                let start = index
                index += 1
                while index < data.count && data[index] != 34 {
                    if data[index] == 92 { index += 1 }
                    index += 1
                }
                guard index < data.count else { throw invalid }
                var next = index + 1
                while next < data.count && [9, 10, 13, 32].contains(data[next]) { next += 1 }
                if next < data.count && data[next] == 58 {
                    guard !stack.isEmpty, let key = try? JSONDecoder().decode(String.self, from: data[start...index])
                    else { throw invalid }
                    guard stack[stack.count - 1].insert(key).inserted else {
                        throw ServerError("duplicateKey", "JSON object contains a duplicate key.")
                    }
                }
            }
            previous = byte
            index += 1
        }
        guard stack.isEmpty, let value = try? JSONDecoder().decode(Self.self, from: data) else { throw invalid }
        return value
    }
}

typealias Payload = JSONValue
