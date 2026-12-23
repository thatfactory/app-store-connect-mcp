import Foundation
import Testing

@testable import AppStoreConnectMCP

/// Protocol manifests and resources are checked independently of the packed executable tests.
struct CatalogTests {
    /// Verify the packaged resource content against the isolated 0.2.2 reference.
    @Test func manifests() throws {
        let catalog = try Catalog()
        let names = catalog.tools.map { $0["name"].text }
        #expect(names.count == 25 && Set(names).count == names.count)
        #expect(catalog.capabilities["tools"].strings == names)
        #expect(catalog.resources.count == 13)
        #expect(catalog.schemas.count == 11)
        var bytes = Data()
        let sorted = catalog.resources.sorted { $0["name"].text < $1["name"].text }
        for item in sorted where item["name"] != "operations" {
            bytes.append(contentsOf: try catalog.read(item["uri"].text).utf8)
        }
        #expect(bytes.sha256 == "e28858c11dba789668312c41e6edbe4990fa14699c06e1b82bca20126ed9cc49")
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/AppStoreConnectMCP/Resources")
        let discovery =
            try Data(contentsOf: source.appendingPathComponent("tools.json"))
            + Data(contentsOf: source.appendingPathComponent("resources.json"))
        #expect(discovery.sha256 == "7d6e640ee721e63c93d18b32efd72c38b8b62c4d2146e1d04605664a7554c13b")
        let sample: Payload = [
            "schemaVersion": 1, "app": ["bundleId": "invalid", "primaryLocale": "en-US"], "localizations": ["en-US"],
            "platforms": ["MAC_OS"],
        ]
        #expect(Catalog.violations(sample, catalog.schemas["app"] ?? .null) == ["app.bundleId"])
        for item in catalog.resources {
            let text = try catalog.read(item["uri"].text)
            if item["name"] == "operations" {
                #expect(text.contains(AppStoreServer.version))
            } else {
                let document = try Payload.parse(Data(text.utf8))
                #expect(document.isObject)
            }
        }
        #expect(throws: ServerError.self) { try catalog.read("appstore://unlisted") }
        #expect(throws: ServerError.self) { try catalog.arguments("list_apps", ["limit": 0]) }
        #expect(throws: ServerError.self) { try catalog.arguments("get_capabilities", ["unexpected": true]) }
        #expect(throws: ServerError.self) {
            try catalog.arguments("plan_testflight_distribution", ["root": "/", "action": "unknown"])
        }
    }

    /// Reject mismatched startup flags and unknown options before opening a transport.
    @Test func startup() throws {
        let config = try Configuration([], environment: [:])
        #expect(config.roots.isEmpty && !config.writes && !config.beta && !config.submission)
        for flags in [
            ["--allow-submission"], ["--allow-beta-distribution"], ["--unknown"], ["--allowed-root", "relative"],
        ] {
            #expect(throws: ServerError.self) { try Configuration(flags, environment: [:]) }
        }
    }

    /// Unrelated processes cannot interleave writes while this checkout is locked.
    @Test func locking() throws {
        let fixture = try Fixture()
        let old = try JournalStore(fixture.root.path, UUID().uuidString.lowercased(), roots: [fixture.parent.path])
        let current = try JournalStore(fixture.root.path, UUID().uuidString.lowercased(), roots: [fixture.parent.path])
        let descriptor = try old.acquire()
        defer { JournalStore.release(descriptor) }
        #expect(throws: ServerError.self) { try current.acquire() }
    }

    /// Verify internal links from the guide and each tool contract.
    @Test func documentation() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let directory = root.appendingPathComponent("Documentation")
        let files =
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) + [
                root.appendingPathComponent("README.md")
            ]
        for document in files where document.pathExtension == "md" {
            let markdown = try String(contentsOf: document, encoding: .utf8)
            for match in markdown.matches(of: #/\]\(([^)]+)\)/#) {
                let value = String(match.1)
                if value.hasPrefix("#") || value.hasPrefix("https://") || value.hasPrefix("http://") { continue }
                let path = try #require(value.components(separatedBy: "#").first)
                let target = document.deletingLastPathComponent().appendingPathComponent(path).standardizedFileURL
                #expect(FileManager.default.fileExists(atPath: target.path))
            }
        }
    }
}
