import CryptoKit
import Foundation

/// Reconstruct the reviewed subset from the exact Apple schema, without modifying either pin.
enum ExtractContract {
    typealias Object = [String: Any]

    /// A mismatch requires a separate contract review.
    enum Failure: Error {
        case changedChecksum
        case differentProjection
        case invalidDocument
        case missingReference
        case missingSelection
    }

    /// Check both original byte streams and the content of all selected methods and dependent schemas.
    static func verify(_ input: String) throws {
        let provenance = try document("contracts/provenance.json")
        guard let fullHash = provenance["schemaSha256"] as? String,
            let excerptHash = provenance["excerptSha256"] as? String
        else {
            throw Failure.invalidDocument
        }
        let source = try document(input, hash: fullHash)
        let pinned = try document("contracts/apple-openapi.json", hash: excerptHash)
        guard let selected = pinned["paths"] as? [String: Object],
            let paths = source["paths"] as? [String: Object],
            let components = source["components"] as? Object,
            let schemas = components["schemas"] as? Object,
            let version = source["openapi"] as? String,
            let info = source["info"] as? Object,
            let expected = provenance["version"] as? String, info["version"] as? String == expected
        else {
            throw Failure.invalidDocument
        }
        var methods: [String: Object] = [:]
        for (path, operations) in selected {
            for method in operations.keys {
                guard let operation = paths[path]?[method] else {
                    throw Failure.missingSelection
                }
                methods[path, default: [:]][method] = operation
            }
        }
        let dependencies = try references(in: methods, from: schemas)
        let reproduced: Object = [
            "openapi": version, "info": info, "paths": methods, "components": ["schemas": dependencies],
        ]
        let actual = try JSONSerialization.data(withJSONObject: reproduced, options: [.sortedKeys])
        guard try JSONSerialization.data(withJSONObject: pinned, options: [.sortedKeys]) == actual else {
            throw Failure.differentProjection
        }
        print("Verified \(expected) with \(methods.count) paths and \(dependencies.count) referenced schemas.")
    }

    // MARK: - Private

    /// Verify the source hash before interpreting unreviewed content.
    private static func document(_ path: String, hash: String? = nil) throws -> Object {
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        if let hash, SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() != hash {
            throw Failure.changedChecksum
        }
        guard let object = try JSONSerialization.jsonObject(with: bytes) as? Object else {
            throw Failure.invalidDocument
        }
        return object
    }

    /// Follow the transitive reference graph while visiting each selected schema only once.
    private static func references(in methods: [String: Object], from schemas: Object) throws -> Object {
        var pending: [Any] = [methods]
        var result: Object = [:]
        let prefix = "#/components/schemas/"
        while let node = pending.popLast() {
            if let array = node as? [Any] {
                pending.append(contentsOf: array)
            } else if let object = node as? Object {
                pending.append(contentsOf: object.values)
                if let pointer = object["$ref"] as? String {
                    let identifier = String(pointer.dropFirst(prefix.count))
                    guard pointer.hasPrefix(prefix), let item = schemas[identifier] else {
                        throw Failure.missingReference
                    }
                    if result[identifier] == nil {
                        result[identifier] = item
                        pending.append(item)
                    }
                }
            }
        }
        return result
    }
}

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("Usage: swift Scripts/ExtractContract.swift /path/to/openapi.oas.json\n".utf8))
    exit(64)
}
do {
    try ExtractContract.verify(CommandLine.arguments[1])
} catch {
    FileHandle.standardError.write(Data("Schema verification failed: \(error)\n".utf8))
    exit(1)
}
