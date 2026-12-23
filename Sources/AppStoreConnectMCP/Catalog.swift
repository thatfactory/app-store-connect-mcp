import Foundation

/// The packaged contracts are the single source for discovery and runtime validation.
struct Catalog: Sendable {
    let tools: [Payload]
    let resources: [Payload]
    let schemas: [String: Payload]
    let capabilities: Payload
    /// Load only known manifest paths, independently of the caller's working directory.
    init() throws {
        tools = try Self.json("tools").array
        resources = try Self.json("resources").array
        capabilities = try Self.json("capabilities")
        var schemas: [String: Payload] = [:]
        for resource in resources where resource["name"].text.hasPrefix("schema-") {
            let key = String(resource["name"].text.dropFirst(7))
            schemas[key] = try Self.json("schemas/" + key)
        }
        self.schemas = schemas
    }
    /// Resolve bundled files by an exact URI match.
    func read(_ uri: String) throws -> String {
        guard let resource = resources.first(where: { $0["uri"].text == uri }) else {
            throw ServerError("unknownResource", "Unknown resource.")
        }
        let name = resource["name"].text
        return try String(
            decoding: Self.bytes(
                name == "operations"
                    ? "operations.md"
                    : name == "capabilities" ? "capabilities.json" : "schemas/" + name.dropFirst(7) + ".json"),
            as: UTF8.self)
    }
    /// Apply defaults only after successful validation of caller-supplied values.
    func arguments(_ name: String, _ input: Payload) throws -> Payload {
        guard let tool = tools.first(where: { $0["name"].text == name }) else {
            throw ServerError("unknownTool", "Unknown tool.")
        }
        let schema = tool["inputSchema"]
        if name.contains("testflight") { try checkBeta(name, input) }
        guard Self.valid(input, schema) else {
            throw ServerError("invalidArguments", "Arguments do not match the published tool schema.")
        }
        var result = input
        for (key, spec) in schema["properties"].object where !result.has(key) && spec.has("default") {
            result[key] = spec["default"]
        }
        return result
    }
    /// Interpret the closed JSON Schema vocabulary used in packaged manifests.
    static func valid(_ value: Payload, _ schema: Payload) -> Bool {
        if schema.has("const") && schema["const"] != value { return false }
        if schema.has("enum") && !schema["enum"].array.contains(value) { return false }
        if schema.has("anyOf") && !schema["anyOf"].array.contains(where: { valid(value, $0) }) { return false }
        if schema.has("oneOf") && schema["oneOf"].array.filter({ valid(value, $0) }).count != 1 { return false }
        switch schema["type"].text {
        case "object":
            guard value.isObject, schema["required"].strings.allSatisfy(value.has) else { return false }
            for (key, item) in value.object {
                if schema.has("propertyNames") && !valid(Payload(key), schema["propertyNames"]) { return false }
                let spec = schema["properties"].object[key] ?? schema["additionalProperties"]
                if spec == false || (spec.isObject && !valid(item, spec)) { return false }
            }
            return true
        case "array":
            return value.isArray && value.array.count >= (schema["minItems"].integer ?? 0)
                && value.array.count <= (schema["maxItems"].integer ?? Int.max)
                && value.array.allSatisfy { valid($0, schema["items"]) }
        case "boolean": return value.isBool
        case "null": return value == .null
        case "integer", "number":
            guard let number = value.integer else { return false }
            return number >= (schema["minimum"].integer ?? Int.min) && number <= (schema["maximum"].integer ?? Int.max)
        case "string":
            guard let text = value.string, text.utf16.count >= (schema["minLength"].integer ?? 0),
                text.utf16.count <= (schema["maxLength"].integer ?? Int.max)
            else { return false }
            if let pattern = schema["pattern"].string, !text.matches(pattern) { return false }
            switch schema["format"].text {
            case "uuid": return UUID(uuidString: text) != nil
            case "uri": return URL(string: text)?.scheme != nil
            case "email": return text.matches(#"^[^@\s]+@[^@\s]+\.[^@\s]+$"#)
            default: return true
            }
        case "": return schema.has("anyOf") || schema.has("oneOf") || schema.has("const") || schema.has("enum")
        default: return false
        }
    }
    /// Locate invalid fields using only public schema names and array offsets.
    static func violations(_ value: Payload, _ schema: Payload) -> [String] {
        var result: [String] = []
        func visit(_ input: Payload, _ rule: Payload, _ path: [String]) {
            guard result.count < 201, !valid(input, rule) else { return }
            let count = result.count
            if rule["type"] == "object", input.isObject {
                for name in rule["properties"].object.keys.sorted() {
                    if input.has(name) {
                        visit(input[name], rule["properties"][name], path + [name])
                    } else if rule["required"].strings.contains(name) {
                        result.append((path + [name]).joined(separator: "."))
                    }
                }
            } else if rule["type"] == "array", input.isArray {
                for (offset, item) in input.array.enumerated() {
                    if result.count >= 201 { break }
                    visit(item, rule["items"], path + [String(offset)])
                }
            }
            if count == result.count { result.append(path.joined(separator: ".")) }
        }
        visit(value, schema, [])
        return result
    }
    // MARK: - Private
    /// Decode one packaged schema.
    private static func json(_ name: String) throws -> Payload { try Payload.parse(bytes(name + ".json")) }
    /// Read a path selected by a bundled manifest.
    private static func bytes(_ name: String) throws -> Data {
        guard let url = Bundle.module.resourceURL else {
            throw ServerError("missingResource", "Reinstall the native package.")
        }
        return try Data(contentsOf: url.appendingPathComponent("Resources/" + name))
    }
}

extension String {
    /// Anchor trailing dollar assertions at the absolute end of the input.
    func matches(_ pattern: String) -> Bool {
        let strict = pattern.hasSuffix("$") ? String(pattern.dropLast()) + "\\z" : pattern
        return range(of: strict, options: .regularExpression) != nil
    }
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
