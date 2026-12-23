import CryptoKit
import Foundation
import HTTPTypes
import HTTPTypesFoundation
import Testing

@testable import AppStoreConnectMCP

/// An isolated AppStore directory and ephemeral credentials for the injected transport only.
final class Fixture: Sendable {
    let parent = URL(
        fileURLWithPath: RepositoryFiles.canonical(FileManager.default.temporaryDirectory.path)
            ?? FileManager.default.temporaryDirectory.path
    ).appendingPathComponent(
        "Synthetic \(UUID())")
    var root: URL { parent.appendingPathComponent("AppStore") }
    var selection: Payload { ["root": Payload(root.path)] }
    let catalog: Catalog
    let environment: [String: String]
    let provider = Provider()

    /// Build a known repository without reading the current process environment.
    init() throws {
        catalog = try Catalog()
        environment = [
            "APP_STORE_KEY_ID": "KEY", "APP_STORE_ISSUER_ID": "issuer",
            "APP_STORE_PRIVATE_KEY": P256.Signing.PrivateKey().pemRepresentation,
        ]
        try put(
            "app.json",
            [
                "schemaVersion": 1, "app": ["bundleId": "com.test.app", "primaryLocale": "en-US"],
                "platforms": ["MAC_OS"], "localizations": ["en-US"],
            ])
    }
    deinit { try? FileManager.default.removeItem(at: parent) }

    /// Create a fixture and any missing intermediate directories.
    func put(_ path: String, _ bytes: Data) throws {
        let destination = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: destination)
    }

    /// Encode a synthetic repository document.
    func put(_ path: String, _ payload: Payload) throws { try put(path, payload.encoded()) }

    /// Force network traffic through the actor even for failure and cancellation tests.
    func service(
        _ flags: [String] = ["--allow-writes"], extra: [String: String] = [:],
        transfer: @escaping @Sendable (StoragePart, Data) async throws -> Void = { _, _ in
            Issue.record("Unexpected upload")
        }
    ) throws -> Service {
        let config = try Configuration(
            ["--allowed-root", parent.path] + flags,
            environment: environment.merging(extra, uniquingKeysWith: { _, new in new }))
        return Service(
            config: config, catalog: catalog, send: { [provider] in try await provider.send($0, $1) },
            transfer: transfer)
    }
}

/// Synthetic transport supporting mutable JSON:API collections and dropped acknowledgements.
actor Provider {
    typealias Handler =
        @Sendable (_ path: String, _ method: HTTPRequest.Method, _ data: Payload, _ routes: inout [String: Payload])
        throws -> Payload
    private var routes: [String: Payload] = [:]
    private var handler: Handler?
    private(set) var writes: [String] = []
    private(set) var reads: [String] = []
    private(set) var bodies: [Payload] = []
    /// Configure an explicit response by URL path.
    func set(_ path: String, _ data: Payload) { routes[path] = data }
    /// Add a deterministic transaction handler to all write requests.
    func onWrite(_ handler: @escaping Handler) { self.handler = handler }

    /// Enforce origin and authentication without recording tokens.
    func send(_ request: HTTPRequest, _ body: Data?) throws -> (HTTPResponse, Data) {
        let url = try #require(request.url)
        #expect(url.host == "api.appstoreconnect.apple.com" && url.scheme == "https")
        let bearerPresent = request.headerFields[.authorization]?.hasPrefix("Bearer ") == true
        #expect(bearerPresent)
        let path = url.path
        if request.method == .get {
            reads.append(path)
            guard let value = routes[path] else {
                Issue.record("Unexpected GET \(path)")
                throw URLError(.badURL)
            }
            if value == .null { return (HTTPResponse(status: .notFound), Data()) }
            return (HTTPResponse(status: .ok), try Payload.object(["data": value]).encoded())
        }
        let data = try body.map { try Payload.parse($0)["data"] } ?? .null
        writes.append(path)
        bodies.append(data)
        let callback = try #require(handler)
        let answer = try callback(path, request.method, data, &routes)
        return (HTTPResponse(status: .ok), try Payload.object(["data": answer]).encoded())
    }
}

extension Service {
    /// Exercise the same argument checks as the MCP adapter.
    func call(_ name: String, _ input: Payload) async throws -> Payload {
        try await invoke(name, catalog.arguments(name, input))
    }
}

extension JSONValue {
    /// Bind host approval to every operation actually reviewed.
    var approval: Self {
        only(["planId", "digest"]).adding([
            "operationIds": Payload(self["operations"].array.map(\.id)), "authorization": ["confirmedByHost": true],
        ])
    }
}

/// Assert the public code without reflecting sensitive requests or responses.
func expectCode(_ expected: String, _ body: () async throws -> Payload) async {
    do {
        _ = try await body()
        Issue.record("Expected \(expected)")
    } catch { #expect(ServerError.safe(error).code == expected) }
}
