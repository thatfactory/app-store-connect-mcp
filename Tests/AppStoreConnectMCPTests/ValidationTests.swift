import Foundation
import Testing

@testable import AppStoreConnectMCP

/// Exercise offline validation against a fresh repository without any Apple account configuration.
final class ValidationTests: Sendable {
    private let fixture: Fixture
    private let version = "versions/macOS/1.0/"
    private let locales = ["en-US", "de-DE", "fr-FR", "ja", "pt-BR"]
    private let reviewKey = "APPSTORE_REVIEW_DEMO_PASSWORD"
    private let textSelection: Payload = ["domains": ["appInfo", "versionMetadata"]]

    /// Declare all supported storefronts on a single Mac release.
    init() throws {
        fixture = try Fixture()
        try fixture.put(
            "app.json",
            [
                "schemaVersion": 1,
                "app": ["appStoreId": "123", "bundleId": "com.example.synthetic", "primaryLocale": "en-US"],
                "platforms": ["MAC_OS"], "localizations": Payload(locales),
            ])
        try fixture.put(version + "version.json", ["schemaVersion": 1, "platform": "MAC_OS", "versionString": "1.0"])
    }

    /// Normalize text for upload without touching source bytes, intentional spaces, or diagnostics.
    @Test func localizedText() throws {
        let original = Data("  Café 日本語 😀\r\nSecond line\r\n".utf8)
        for locale in locales {
            let folder = version + "localizations/" + locale + "/"
            try fixture.put("info/" + locale + ".json", ["name": "Synthetic app"])
            try fixture.put(folder + "metadata.json", Payload.object([:]))
            try fixture.put(folder + "description.txt", original)
        }
        let first = try validate()
        #expect(first.valid)
        let path = version + "localizations/ja/description.txt"
        #expect(first.desired[path] == "  Café 日本語 😀\nSecond line")
        #expect(try Data(contentsOf: fixture.root.appendingPathComponent(path)) == original)
        let repeated = try validate()
        #expect(repeated.report == first.report)
        #expect(repeated.files.hashes == first.files.hashes)
    }

    /// An explicit German text selection does not inspect unrelated files or resolve private fields.
    @Test func selectedScope() throws {
        let screenshot = version + "localizations/ja/screenshots.json"
        let review = version + "review.json"
        try fixture.put(screenshot, Data("invalid".utf8))
        try fixture.put(review, ["demoAccountPassword": ["env": Payload(reviewKey)]])
        let selected = try validate(textSelection.adding(["locales": ["de-DE"]]))
        #expect(selected.valid)
        #expect(!selected.files.hashes.has(review))
        #expect(!selected.files.hashes.has(screenshot))
    }

    /// Reject ambiguous or unbounded documents, including keys made identical by escape decoding.
    @Test func strictJSON() throws {
        let nested = String(repeating: "[", count: 65) + "0" + String(repeating: "]", count: 65)
        for input in [#"{"a":1,"a":2}"#, #"{"a":1,"\u0061":2}"#, "{}{}", "[1,]", #"{"a":NaN}"#, "1e999", nested] {
            #expect(throws: ServerError.self) { try Payload.parse(Data(input.utf8)) }
        }
        let accepted = try Payload.parse(Data(#"{"a":[true,null,"brace } in string"]}"#.utf8))
        #expect(accepted == ["a": [true, .null, "brace } in string"]])
    }

    /// Enforce closed schemas for writable fields, locale names and schema revisions.
    @Test func invalidSelections() throws {
        try fixture.put("info/en-US.json", ["name": "Fine", "subtile": "typo"])
        #expect(try !validate().valid)
        #expect(throws: ServerError.self) { try validate(["locales": ["jp"]]) }
        try fixture.put("info/en-US.json", ["name": "Fine"])
        var app = try validate().app
        app["schemaVersion"] = 2
        try fixture.put("app.json", app)
        #expect(try !validate().valid)
    }

    /// Omission, explicit removal and an empty string have separate meanings in a plan.
    @Test func distinguishEmptyValues() throws {
        try fixture.put("info/en-US.json", ["subtitle": .null])
        try fixture.put("info/de-DE.json", ["subtitle": ""])
        let selected = try validate(["domains": ["appInfo"]])
        #expect(selected.valid)
        #expect(selected.desired["info/en-US.json"] == ["subtitle": .null])
        #expect(selected.desired["info/de-DE.json"] == ["subtitle": ""])
        #expect(!selected.desired.has("info/fr-FR.json"))
    }

    /// Use the keyword byte budget and conservative UTF-16 limits for names.
    @Test func unicodeBudgets() throws {
        let path = version + "localizations/ja/keywords.txt"
        try fixture.put(path, Data(String(repeating: "日", count: 34).utf8))
        try fixture.put("info/en-US.json", ["name": Payload(String(repeating: "😀", count: 16))])
        let result = try validate()
        #expect(!result.valid)
        #expect(result.report["measurements"][path]["utf8Bytes"] == 102)
        #expect(result.diagnostics.contains { $0["rule"] == "fieldLimit" && $0["path"].text == path })
        #expect(result.diagnostics.contains { $0["path"] == "info/en-US.json" && $0["severity"] == "error" })
    }

    /// Malformed text, placeholders and credentials in URLs cannot be reflected in diagnostics.
    @Test func safeDiagnostics() throws {
        try fixture.put(version + "localizations/en-US/description.txt", Data([0xff]))
        try fixture.put(
            "info/de-DE.json", ["name": "TODO app", "privacyPolicyUrl": "https://synthetic-user@example.com"])
        let result = try validate()
        #expect(!result.valid)
        let rules = result.diagnostics.map { $0["rule"].text }
        #expect(rules.contains("invalidUtf8"))
        #expect(rules.contains("placeholder"))
        #expect(rules.contains("invalidUrl"))
        #expect(try !result.report.serialized().contains("synthetic-user"))
    }

    /// Reject escaped paths before recording content, hashes or decoded images.
    @Test func screenshotEscapes() throws {
        let outside = fixture.parent.appendingPathComponent("outside.png")
        try Data("outside synthetic content".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: fixture.root.appendingPathComponent("escape.png"), withDestinationURL: outside)
        for reference in ["../outside.png", "https://untrusted.test/a.png", "escape.png"] {
            let result = try screenshots([reference])
            #expect(!result.valid)
            #expect(!result.files.hashes.has(reference))
            #expect(!result.images.has(reference))
            #expect(try !result.desired.serialized().contains("outside synthetic content"))
        }
        #expect(throws: ServerError.self) { try validate(["root": Payload(fixture.parent.path)]) }
    }

    /// Detect missing and duplicate sources along with unmaterialized Git LFS images.
    @Test func invalidReferences() throws {
        let source = "assets/image.png"
        try fixture.put(
            source, Data("version https://git-lfs.github.com/spec/v1\noid sha256:synthetic\nsize 123\n".utf8))
        let result = try screenshots([source, source, "assets/missing.png"])
        let rules = result.diagnostics.map { $0["rule"].text }
        for rule in ["gitLfsPointer", "missingFile", "duplicateValue"] { #expect(rules.contains(rule)) }
    }

    /// Resolve only field-specific references and bind the secret to the plan without exposing it.
    @Test func privateReferences() throws {
        let path = version + "review.json"
        try fixture.put(path, ["demoAccountRequired": true, "demoAccountPassword": ["env": Payload(reviewKey)]])
        let selection: Payload = ["domains": ["review"]]
        #expect(try !validate(selection).valid)
        let first = try validate(selection, [reviewKey: "synthetic-one"])
        let second = try validate(selection, [reviewKey: "synthetic-two"])
        #expect(first.valid && second.valid)
        let initial = try Snapshot("metadata", first, "test", [:]).binding
        let changed = try Snapshot("metadata", second, "test", [:]).binding
        #expect(initial["secretFingerprint"] != changed["secretFingerprint"])
        #expect(try !first.report.serialized().contains("synthetic-one"))
        #expect(try !initial.serialized().contains("synthetic-one"))
        try fixture.put(path, ["demoAccountPassword": ["env": "APPSTORE_CONNECT_API_KEY_CONTENT"]])
        #expect(try !validate(selection, ["APPSTORE_CONNECT_API_KEY_CONTENT": "synthetic-three"]).valid)
        try fixture.put(path, ["demoAccountPassword": "literal-forbidden"])
        #expect(try !validate(selection).valid)
    }

    /// Keep disjoint size and identity failures visible in a single report.
    @Test func oversizedAndMismatched() throws {
        try fixture.put(version + "localizations/en-US/description.txt", Data(repeating: 97, count: 1_048_577))
        try fixture.put(version + "version.json", ["schemaVersion": 1, "platform": "MAC_OS", "versionString": "1.1"])
        let rules = try validate().diagnostics.map { $0["rule"].text }
        #expect(rules.contains("inputLimit"))
        #expect(rules.contains("versionMismatch"))
    }

    /// Keep the checked-in sample usable without credentials or network access.
    @Test func sampleRepository() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("examples/minimal/AppStore")
        let config = try Configuration(["--allowed-root", root.path], environment: [:])
        let sample = try Repository(["root": Payload(root.path)], config: config, catalog: fixture.catalog)
        #expect(sample.valid)
    }

    /// A cancelled task cannot return an apparently valid report.
    @Test func cancelledValidation() async {
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try validate().valid
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    /// Account for all entries, including files, across a shared directory budget.
    @Test func directoryBudget() throws {
        let files = try RepositoryFiles(fixture.root.path, [fixture.root.path])
        for number in 0..<1000 {
            try fixture.put("batch/\(number)", Data())
        }
        #expect(try files.directories("batch").isEmpty)
        #expect(try files.directories("batch").isEmpty)
        do {
            _ = try files.directories("versions")
            Issue.record("An additional directory exceeded the shared budget.")
        } catch { #expect(ServerError.safe(error).code == "inputLimit") }
    }

    /// A pre-cancelled read never returns names, even for an existing directory.
    @Test func cancelledEnumeration() async {
        let cancelled = Task {
            let files = try RepositoryFiles(fixture.root.path, [fixture.root.path])
            withUnsafeCurrentTask { $0?.cancel() }
            return try files.directories("versions")
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    // MARK: - Private

    /// Limit every selection to this fixture and an explicitly supplied environment.
    private func validate(_ selection: Payload? = nil, _ environment: [String: String] = [:]) throws -> Repository {
        let arguments = fixture.selection.adding(["platform": "macOS", "version": "1.0"]).adding(
            selection ?? textSelection)
        let config = try Configuration(["--allowed-root", fixture.root.path], environment: environment)
        return try Repository(arguments, config: config, catalog: fixture.catalog)
    }

    /// Write one synthetic desktop set and validate only its referenced assets.
    private func screenshots(_ references: [String]) throws -> Repository {
        try fixture.put(
            version + "localizations/en-US/screenshots.json",
            ["mode": "replace", "sets": ["APP_DESKTOP": Payload(references)]])
        return try validate(["domains": ["screenshots"]])
    }
}
