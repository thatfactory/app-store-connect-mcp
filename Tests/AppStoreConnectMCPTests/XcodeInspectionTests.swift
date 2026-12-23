import Foundation
import Testing

@testable import AppStoreConnectMCP

/// One private, synthetic checkout per test. Nothing in the checkout may be executed.
final class XcodeInspectionTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .resolvingSymlinksInPath()
    private var args: Payload = [
        "project": "App.xcodeproj", "target": "App", "configuration": "Release", "platform": "MAC_OS",
    ]
    private var objects: Payload = [
        "ROOT": ["isa": "PBXProject", "buildConfigurationList": "PC"],
        "APP": [
            "isa": "PBXNativeTarget", "name": "App", "productType": "com.apple.product-type.application",
            "buildConfigurationList": "TC",
        ],
        "EXT": [
            "isa": "PBXNativeTarget", "name": "Extension", "productType": "com.apple.product-type.app-extension",
            "buildConfigurationList": "TC",
        ],
        "TEST": [
            "isa": "PBXNativeTarget", "name": "Tests", "productType": "com.apple.product-type.bundle.unit-test",
            "buildConfigurationList": "TC",
        ],
        "PC": ["buildConfigurations": ["P"]], "TC": ["buildConfigurations": ["T"]],
        "P": [
            "name": "Release",
            "buildSettings": [
                "SDKROOT": "auto", "SUPPORTED_PLATFORMS": "macosx", "PREFIX": "com.test", "DEVELOPMENT_TEAM": "TEAM123",
            ],
        ],
        "T": [
            "name": "Release",
            "buildSettings": [
                "PRODUCT_BUNDLE_IDENTIFIER": "$(PREFIX).${TARGET_NAME}", "CODE_SIGN_ENTITLEMENTS": "App.entitlements",
                "ENABLE_APP_SANDBOX": "YES",
            ],
        ],
    ]

    /// Use a real local project structure with synthetic identifiers and entitlement keys.
    init() throws {
        args["root"] = Payload(folder.path)
        try save()
        let entitlements: Payload = [
            "com.apple.security.app-sandbox": true, "com.apple.developer.associated-domains": ["applinks:test.invalid"],
            "com.apple.unknown": true,
        ]
        try entitlements.encoded().write(to: folder.appendingPathComponent("App.entitlements"))
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Build settings, file hashes and exact target selection leave the project untouched.
    @Test func inspectApp() throws {
        let project = folder.appendingPathComponent("App.xcodeproj/project.pbxproj")
        let before = try Data(contentsOf: project)
        let result = try inspect()
        #expect(result["bundleIdentifier"] == "com.test.App")
        #expect(result["developmentTeam"] == "TEAM123")
        #expect(result["issuerIdIsNotDevelopmentTeam"] == true)
        #expect(result["sandboxEnabled"] == true)
        #expect(result["unresolved"] == [])
        #expect(result["provenance"].array.count == 3)
        #expect(result["sourceHashes"]["App.xcodeproj/project.pbxproj"].text == before.sha256)
        #expect(result["projectModified"] == false)
        #expect(try Data(contentsOf: project) == before)
    }

    /// An extension must be explicitly selected.
    @Test func inspectExtension() throws {
        args["target"] = "Extension"
        #expect(try inspect()["productType"] == "com.apple.product-type.app-extension")
    }

    /// The inspector never guesses an SDK, target or configuration.
    @Test(arguments: [
        ("platform", "IOS", "platformMismatch"), ("target", "Tests", "unsupportedTarget"),
        ("configuration", "Debug", "configurationSelectionRequired"), ("target", "Missing", "targetSelectionRequired"),
        ("project", "../App.xcodeproj", "unsafePath"), ("workspace", "../App.xcworkspace", "unsafePath"),
    ])
    func rejectSelection(field: String, value: String, code: String) throws {
        args[field] = Payload(value)
        #expect {
            _ = try self.inspect()
        } throws: { error in
            (error as? ServerError)?.code == code
        }
    }

    /// Duplicate target names remain ambiguous.
    @Test func duplicateTarget() throws {
        objects["SECOND"] = objects["APP"]
        try save()
        #expect(throws: ServerError.self) { try inspect() }
    }

    /// Conditional, external and recursive substitutions must stay provisional.
    @Test(arguments: ["$(MISSING)", "$(PRODUCT_BUNDLE_IDENTIFIER)"])
    func unresolvedSettings(value: String) throws {
        objects["T"]["buildSettings"]["PRODUCT_BUNDLE_IDENTIFIER"] = Payload(value)
        objects["T"]["buildSettings"]["OTHER[sdk=macosx*]"] = "value"
        objects["T"]["baseConfigurationReference"] = "external"
        try save()
        let result = try inspect()
        #expect(result["valuesAreProvisional"] == true)
        #expect(!result.has("bundleIdentifier"))
        #expect(result["unresolved"].array.count >= 3)
    }

    /// Entitlements for sandbox access remain separate from portal proposals.
    @Test func entitlementMapping() {
        let result = XcodeInspection.mapEntitlements([
            "com.apple.security.network.client": true, "com.apple.security.unknown": true,
            "com.apple.security.application-groups": ["group.test"], "aps-environment": "production",
            "com.apple.developer.game-center": false,
        ])
        #expect(result["sandboxOnly"] == ["com.apple.security.network.client"])
        #expect(result["unresolved"] == ["com.apple.security.unknown"])
        #expect(result["proposals"].array.count == 2)
        #expect(result["proposals"].array.contains { $0["confidence"] == "requiresSetup" })
    }

    /// Traversal must fail even when the file is absent.
    @Test func entitlementEscape() throws {
        objects["T"]["buildSettings"]["CODE_SIGN_ENTITLEMENTS"] = "../outside"
        try save()
        #expect(throws: ServerError.self) { try inspect() }
    }

    /// Reject malformed static input and unsafe entity declarations before any tool evaluation.
    @Test(arguments: ["not a plist", "<!ENTITY x 'test'>"])
    func invalidPlist(text: String) throws {
        try Data(text.utf8).write(to: folder.appendingPathComponent("App.entitlements"))
        #expect(throws: ServerError.self) { try inspect() }
    }

    /// Only direct group membership can be established without a full workspace parser.
    @Test func workspaceMembership() throws {
        args["workspace"] = "App.xcworkspace"
        let workspace = folder.appendingPathComponent("App.xcworkspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        let file = workspace.appendingPathComponent("contents.xcworkspacedata")
        let reference = #"<FileRef location="group:App.xcodeproj"></FileRef>"#
        try Data("<Workspace>\(reference)</Workspace>".utf8).write(to: file)
        #expect(try inspect()["unresolved"] == [])
        try Data("<Workspace><Group>\(reference)</Group></Workspace>".utf8).write(to: file)
        #expect(try inspect()["valuesAreProvisional"] == true)
    }

    /// Paths are relative to the selected project, even in a checkout with multiple entitlement files.
    @Test func nestedProject() throws {
        args["project"] = "Nested/App.xcodeproj"
        try save()
        let nested = folder.appendingPathComponent("Nested/App.entitlements")
        let bytes = try PropertyListSerialization.data(
            fromPropertyList: ["aps-environment": "production"], format: .xml, options: 0)
        try bytes.write(to: nested)
        let proposals = try inspect()["capabilities"]["proposals"].array
        #expect(proposals.map { $0["capability"] } == ["PUSH_NOTIFICATIONS"])
    }

    /// Exercise native OpenStep decoding over a pipe larger than a single write.
    @Test func openStepEntitlements() throws {
        let large = String(repeating: "x", count: 100_000)
        let data = Data("{ \"aps-environment\" = \"\(large)\"; }".utf8)
        try data.write(to: folder.appendingPathComponent("App.entitlements"))
        let result = try inspect()
        #expect(result["capabilities"]["proposals"].array.count == 1)
        #expect(try !result.serialized().contains(large))
    }

    // MARK: - Private

    /// Save a static test project, never a buildable target.
    private func save() throws {
        let directory = folder.appendingPathComponent(args["project"].text)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let document: Payload = ["rootObject": "ROOT", "objects": objects]
        try document.encoded().write(to: directory.appendingPathComponent("project.pbxproj"))
    }

    /// Exercise the production decoder within the private test root.
    private func inspect() throws -> Payload {
        try XcodeInspection.inspect(args, roots: [#require(RepositoryFiles.canonical(folder.path))])
    }
}
