import Foundation
import HTTPTypes
import Testing

@testable import AppStoreConnectMCP

/// Discovery and exports use the same exact app selection as mutation plans.
struct MetadataTests {
    let fixture: Fixture
    let service: Service
    let target: Payload = ["appStoreId": "123", "bundleId": "com.test.app", "platform": "MAC_OS", "version": "1.0"]
    let infoPath = "/v1/appInfos/INFO/appInfoLocalizations"
    let reviewPath = "/v1/appStoreVersions/VERSION/appStoreReviewDetail"
    let localPrefix = "versions/macOS/1.0/"
    let localVersion: Payload = [
        "schemaVersion": 1, "platform": "MAC_OS", "versionString": "1.0", "releaseType": "MANUAL",
    ]
    let protectedValue = "synthetic-review-email@example.invalid"

    /// Declare matching version, immutable identity and one editable locale.
    init() async throws {
        fixture = try Fixture()
        service = try fixture.service(extra: ["APPSTORE_REVIEW_EMAIL": protectedValue])
        let app: Payload = [
            "schemaVersion": 1, "app": ["appStoreId": "123", "bundleId": "com.test.app", "primaryLocale": "en-US"],
            "platforms": ["MAC_OS"], "localizations": ["en-US"],
        ]
        try fixture.put("app.json", app)
        try fixture.put(localPrefix + "version.json", localVersion)
        try fixture.put("info/en-US.json", ["name": "New app"])
        let remoteApp: Payload = [
            "id": "123", "type": "apps",
            "attributes": ["bundleId": "com.test.app", "name": "Old app", "primaryLocale": "en-US", "sku": "TEST"],
        ]
        let version: Payload = [
            "type": "appStoreVersions", "id": "VERSION",
            "attributes": localVersion.excluding(["schemaVersion"]).adding(["appVersionState": "PREPARE_FOR_SUBMISSION"]
            ),
        ]
        await fixture.provider.set(
            "/v1/apps", [remoteApp, ["id": "1", "type": "apps", "attributes": ["bundleId": "another.example"]]])
        await fixture.provider.set("/v1/apps/123", remoteApp)
        await fixture.provider.set("/v1/apps/123/appStoreVersions", [version])
        await fixture.provider.set(
            "/v1/apps/123/appInfos",
            [["id": "INFO", "type": "appInfos", "attributes": ["state": "PREPARE_FOR_SUBMISSION"]]])
        await fixture.provider.set(
            infoPath,
            [
                [
                    "id": "LOCAL", "type": "appInfoLocalizations",
                    "attributes": ["locale": "en-US", "name": "Old app", "subtitle": "Keep"],
                ]
            ])
        await fixture.provider.set(
            "/v1/appStoreVersions/VERSION/appStoreVersionLocalizations",
            [
                [
                    "id": "TEXT", "type": "appStoreVersionLocalizations",
                    "attributes": ["locale": "en-US", "description": "Example"],
                ]
            ])
        await fixture.provider.set("/v1/appStoreVersionLocalizations/TEXT/appScreenshotSets", [])
        await fixture.provider.set(
            reviewPath,
            [
                "id": "REVIEW", "type": "appStoreReviewDetails",
                "attributes": [
                    "contactEmail": Payload(protectedValue), "notes": "Private reviewer text",
                    "demoAccountRequired": false,
                ],
            ])
    }

    /// Reject mismatched bundle IDs and export only environment references into a fresh directory.
    @Test func export() async throws {
        let list = try await service.call("list_apps", ["limit": 1])
        #expect(list["total"] == 2 && list["truncated"] == true)
        let known = try await service.call("prepare_app_record", ["bundleId": "com.test.app"])
        #expect(known["status"] == "existing" && known["app"].id == "123")
        let bootstrap = try await service.call("prepare_app_record", ["bundleId": "com.test.new"])
        #expect(bootstrap["status"] == "manualActionRequired")
        await expectCode("identityMismatch") {
            try await service.call("get_app_store_state", target.adding(["bundleId": "com.test.new"]))
        }
        let state = try await service.call("get_app_store_state", target)
        #expect(state["editable"] == true)
        #expect(try !state.serialized().contains(protectedValue))
        let directory = fixture.parent.appendingPathComponent("Export")
        let input = target.adding(["destination": Payload(directory.path)])
        let result = try await service.call("export_app_store_state", input)
        #expect(result["files"].strings.contains("export-inventory.json"))
        let file = try String(
            contentsOf: directory.appendingPathComponent(localPrefix + "review.json"), encoding: .utf8)
        #expect(file.contains("APPSTORE_REVIEW_EMAIL"))
        #expect(!file.contains(protectedValue) && !file.contains("Private reviewer text"))
        await #expect(throws: ServerError.self) { try await service.call("export_app_store_state", input) }
        #expect(await fixture.provider.writes.isEmpty)
    }

    /// Only changed fields are sent and a second observation becomes a no-op.
    @Test func preserveOmissions() async throws {
        let input = fixture.selection.adding([
            "platform": "macOS", "version": "1.0", "locales": ["en-US"], "domains": ["appInfo"],
        ])
        let plan = try await service.call("plan_metadata_changes", input)
        #expect(plan["operations"].array.count == 1)
        await fixture.provider.onWrite { [infoPath] path, method, data, routes in
            #expect(method == .patch && path == "/v1/appInfoLocalizations/LOCAL")
            #expect(data.attributes == ["name": "New app"])
            var existing = try #require(routes[infoPath]?.array.first)
            existing["attributes"] = existing.attributes.adding(data.attributes)
            routes[infoPath] = [existing]
            return existing
        }
        let result = try await service.call("apply_plan", plan.approval)
        #expect(result["state"] == "complete")
        let next = try await service.call("plan_metadata_changes", input)
        #expect(next["noOp"] == true)
        #expect(await fixture.provider.writes.count == 1)
    }

    /// Secret references are validated against a fixed vocabulary and redacted in memory projections and files.
    @Test func privateReview() async throws {
        let input = fixture.selection.adding([
            "platform": "macOS", "version": "1.0", "locales": ["en-US"], "domains": ["review"],
        ])
        try fixture.put(localPrefix + "review.json", ["contactEmail": ["env": "APPSTORE_REVIEW_EMAIL"]])
        let withoutEnvironment = try await fixture.service().call("validate_repository", input)
        #expect(withoutEnvironment["valid"] == false)
        await fixture.provider.set(
            reviewPath,
            ["id": "REVIEW", "type": "appStoreReviewDetails", "attributes": ["contactEmail": "older@example.invalid"]])
        let plan = try await service.call("plan_metadata_changes", input)
        #expect(plan["operations"].array.first?["sensitive"] == true)
        let serialized = try plan.serialized()
        let file = try String(contentsOfFile: plan["planPath"].text, encoding: .utf8)
        for value in [protectedValue, "older@example.invalid"] {
            #expect(!serialized.contains(value))
            #expect(!file.contains(value))
        }
    }
}
