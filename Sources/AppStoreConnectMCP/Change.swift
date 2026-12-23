import Foundation

/// A trusted adapter binds one immutable write to a precise postcondition.
struct Change: Sendable {
    let id: String
    let key: String
    let dependencies: [String]
    let affects: Set<String>
    let review: Payload
    let internalValue: Payload
    let dispatch: @Sendable (Payload) async throws -> Void
    let verify: @Sendable (Payload) -> Bool
    let receipt: @Sendable (Payload) -> [String]
    /// Bind execution closures to the captured inputs, never a path or request supplied at apply time.
    init(
        _ domain: String, _ key: String, _ before: Payload, _ after: Payload, scope: String, kind: String? = nil,
        identifier: String? = nil, dependencies: [String] = [], affects: [String] = [], sensitive: Bool = false,
        payload: Payload = .null, verify: (@Sendable (Payload) -> Bool)? = nil,
        receipt: (@Sendable (Payload) -> [String])? = nil, dispatch: @escaping @Sendable (Payload) async throws -> Void
    ) {
        let identity = identifier ?? Self.identifier(domain, key)
        self.id = identity
        self.key = key
        self.dependencies = dependencies
        self.affects = Set(affects + [key])
        let record: Payload = [
            "id": Payload(identity), "domain": Payload(domain),
            "kind": Payload(kind ?? (before == .null ? "create" : "update")), "key": Payload(key),
            "scope": Payload(scope), "dependencies": Payload(dependencies), "sensitive": Payload(sensitive),
            "before": sensitive ? "[redacted]" : before, "after": sensitive ? "[redacted]" : after,
        ]
        review = record
        internalValue = record.adding([
            "before": before, "after": after, "payload": payload, "affects": Payload(self.affects.sorted()),
        ])
        self.dispatch = dispatch
        self.verify = verify ?? { remote in remote[key].matchesFields(after) }
        self.receipt = receipt ?? { remote in remote[key].id.isEmpty ? [] : [remote[key].id] }
    }
    /// Preserve deterministic operation IDs independently from process-only approval digests.
    static func identifier(_ domain: String, _ key: String) -> String {
        (domain == "provisioning" ? "provision" : domain) + "-" + Data(key.utf8).sha256.prefix(24)
    }
}

extension JSONValue {
    /// Compare only managed fields, retaining the distinction between absent and null.
    func matchesFields(_ expected: Self) -> Bool {
        isObject && expected.isObject && expected.object.allSatisfy { key, value in object[key] == value }
    }
    var flattened: Self { attributes.adding(only(["id"])) }
}
