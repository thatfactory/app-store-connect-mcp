import Foundation
import HTTPTypes
import Testing

@testable import AppStoreConnectMCP

/// End-to-end synthetic Apple provider transitions for a four-operation production submission.
struct SubmissionTests {
    let fixture: Fixture
    let service: Service
    var selection: Payload { fixture.selection.adding(["platform": "MAC_OS", "version": "1.0", "buildId": "BUILD"]) }
    var input: Payload {
        selection.adding([
            "manualConfirmations": [
                "privacyDeclarations": true, "ageRating": true, "agreementsAndRegionalObligations": true,
                "exportCompliance": true,
            ]
        ])
    }
    private let submissions = "/v1/apps/123/reviewSubmissions"
    private let items = "/v1/reviewSubmissions/SUB/items"

    /// Mirror the old reader fixture including selected screenshot originals and current schedule.
    init() async throws {
        let metadata = try await MetadataTests()
        fixture = metadata.fixture
        service = try fixture.service(["--allow-writes", "--allow-submission"])
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("screenshots/rgb.png")
        let bytes = try Data(contentsOf: path)
        let identity = try Screenshot.validate(bytes, "screen.png")
        let review: Payload = [
            "contactFirstName": "Synthetic", "contactLastName": "Reviewer", "contactPhone": "+49 30 123456",
            "contactEmail": "review@example.test", "demoAccountRequired": false,
        ]
        try fixture.put("assets/screen.png", bytes)
        try fixture.put(
            metadata.localPrefix + "localizations/en-US/screenshots.json",
            ["mode": "replace", "sets": ["APP_DESKTOP": ["assets/screen.png"]]])
        try fixture.put(metadata.localPrefix + "review.json", review)
        try fixture.put(
            metadata.localPrefix + "version.json", metadata.localVersion.adding(["releaseType": "AFTER_APPROVAL"]))
        try fixture.put("info/en-US.json", ["name": "Old app"])
        try fixture.put(
            "commerce.json",
            [
                "schemaVersion": 1, "price": ["mode": "free", "baseTerritory": "DEU"],
                "availability": ["territories": ["DEU"], "availableInNewTerritories": true],
            ])
        let provider = fixture.provider
        let version: Payload = [
            "id": "VERSION", "type": "appStoreVersions",
            "attributes": [
                "platform": "MAC_OS", "versionString": "1.0", "appVersionState": "PREPARE_FOR_SUBMISSION",
                "releaseType": "AFTER_APPROVAL",
            ],
        ]
        await provider.set("/v1/apps/123/appStoreVersions", [version])
        await provider.set(
            metadata.reviewPath, ["id": "REVIEW", "type": "appStoreReviewDetails", "attributes": review])
        await provider.set(
            "/v1/appStoreVersionLocalizations/TEXT/appScreenshotSets",
            [["id": "SET", "type": "appScreenshotSets", "attributes": ["screenshotDisplayType": "APP_DESKTOP"]]])
        await provider.set(
            "/v1/appScreenshotSets/SET/appScreenshots",
            [
                [
                    "id": "IMAGE", "type": "appScreenshots",
                    "attributes": [
                        "fileName": "screen.png", "fileSize": identity["size"], "sourceFileChecksum": identity["md5"],
                        "assetDeliveryState": ["state": "COMPLETE"],
                    ],
                ]
            ])
        await provider.set(
            "/v1/appScreenshotSets/SET/relationships/appScreenshots", [["id": "IMAGE", "type": "appScreenshots"]])
        await provider.set(
            "/v1/builds/BUILD",
            [
                "id": "BUILD", "type": "builds",
                "attributes": [
                    "version": "42", "processingState": "VALID", "expired": false, "usesNonExemptEncryption": false,
                ],
            ])
        await provider.set("/v1/builds/BUILD/app", ["id": "123", "type": "apps"])
        await provider.set(
            "/v1/builds/BUILD/preReleaseVersion",
            ["id": "PRE", "type": "preReleaseVersions", "attributes": ["platform": "MAC_OS", "version": "1.0"]])
        await provider.set("/v1/appStoreVersions/VERSION/build", .null)
        await provider.set(submissions, [])
        let territory: Payload = ["id": "DEU", "type": "territories", "attributes": ["currency": "EUR"]]
        let point: Payload = [
            "id": "ZERO", "type": "appPricePoints", "attributes": ["customerPrice": "0"],
            "relationships": ["territory": .link("territories", "DEU"), "app": .link("apps", "123")],
        ]
        await provider.set("/v1/territories", [territory])
        await provider.set("/v1/apps/123/appPriceSchedule", ["id": "PRICE", "type": "appPriceSchedules"])
        await provider.set("/v1/appPriceSchedules/PRICE/baseTerritory", territory)
        await provider.set(
            "/v1/appPriceSchedules/PRICE/manualPrices",
            [
                [
                    "id": "P1", "type": "appPrices", "attributes": ["startDate": .null, "endDate": .null],
                    "relationships": [
                        "territory": .link("territories", "DEU"), "appPricePoint": .link("appPricePoints", "ZERO"),
                    ],
                ]
            ])
        await provider.set("/v1/appPriceSchedules/PRICE/automaticPrices", [])
        await provider.set("/v3/appPricePoints/ZERO", point)
        await provider.set("/v1/apps/123/appPricePoints", [point])
        await provider.set(
            "/v1/apps/123/appAvailabilityV2",
            ["id": "AVAILABLE", "type": "appAvailabilities", "attributes": ["availableInNewTerritories": true]])
        await provider.set(
            "/v2/appAvailabilities/AVAILABLE/territoryAvailabilities",
            [
                [
                    "id": "TA", "type": "territoryAvailabilities",
                    "attributes": ["available": true, "contentStatuses": ["AVAILABLE_FOR_SALE_UNRELEASED_APP"]],
                    "relationships": ["territory": .link("territories", "DEU")],
                ]
            ])
    }

    /// The last acknowledgement can be lost when the version becomes noneditable.
    @Test(arguments: [true, false]) func execute(_ lost: Bool) async throws {
        let readiness = try await service.call("check_release_readiness", selection)
        let blockers = readiness["checks"].array.filter { $0["status"] == "blocked" }
        try #require(blockers.isEmpty)
        let plan = try await service.call("plan_submission", input)
        #expect(plan["summary"]["releaseBehavior"]["warning"].text.contains("publish"))
        #expect(plan["operations"].array.count == 4)
        await expectCode("submissionForbidden") { try await service.call("apply_plan", plan.approval) }
        let subset = Payload(Array(plan.approval["operationIds"].strings.prefix(2)))
        await expectCode("invalidSubmissionApproval") {
            try await service.call("submit_for_review", plan.approval.adding(["operationIds": subset]))
        }
        #expect(await fixture.provider.writes.isEmpty)
        await fixture.provider.onWrite { [items, submissions] path, method, data, routes in
            switch path {
            case "/v1/appStoreVersions/VERSION/relationships/build":
                #expect(data.id == "BUILD" && method == .patch)
                routes["/v1/appStoreVersions/VERSION/build"] = data
            case "/v1/reviewSubmissions":
                #expect(method == .post)
                routes[submissions] = [
                    [
                        "id": "SUB", "type": "reviewSubmissions",
                        "attributes": ["state": "READY_FOR_REVIEW", "platform": "MAC_OS"],
                    ]
                ]
                routes[items] = []
            case "/v1/reviewSubmissionItems":
                #expect(method == .post)
                routes[items] = [data.adding(["id": "ITEM", "attributes": ["state": "READY_FOR_REVIEW"]])]
            case "/v1/reviewSubmissions/SUB":
                #expect(method == .patch && data.attributes["submitted"] == true)
                for route in [submissions, "/v1/apps/123/appStoreVersions", "/v1/apps/123/appInfos"] {
                    var entry = try #require(routes[route]?.array.first)
                    entry["attributes"][route.hasSuffix("/appStoreVersions") ? "appVersionState" : "state"] =
                        "WAITING_FOR_REVIEW"
                    routes[route] = [entry]
                }
                if lost { throw URLError(.networkConnectionLost) }
            default: Issue.record("Unexpected write")
            }
            return [:]
        }
        let result = try await service.call("submit_for_review", plan.approval)
        #expect(result["state"] == "complete")
        #expect(result["operations"].array.last?["state"].text == (lost ? "reconciled" : "confirmed"))
        let next = try await service.call("plan_submission", input)
        #expect(next["noOp"] == true)
        #expect(await fixture.provider.writes.count == 4)
    }

    /// An unrelated draft, an expired build or an unresolved processing state blocks submission.
    @Test(arguments: ["draft", "expired", "processing"]) func blocked(_ reason: String) async throws {
        switch reason {
        case "expired":
            await fixture.provider.set(
                "/v1/builds/BUILD",
                [
                    "id": "BUILD", "type": "builds",
                    "attributes": ["version": "42", "processingState": "VALID", "expired": true],
                ])
        case "processing":
            await fixture.provider.set(
                "/v1/appScreenshotSets/SET/appScreenshots",
                [
                    [
                        "id": "IMAGE", "type": "appScreenshots",
                        "attributes": ["assetDeliveryState": ["state": "UPLOAD_COMPLETE"]],
                    ]
                ])
        default:
            await fixture.provider.set(
                submissions,
                [
                    [
                        "id": "SUB", "type": "reviewSubmissions",
                        "attributes": ["state": "READY_FOR_REVIEW", "platform": "MAC_OS"],
                    ]
                ])
            await fixture.provider.set(
                items,
                [
                    [
                        "id": "ITEM", "type": "reviewSubmissionItems", "attributes": ["state": "READY_FOR_REVIEW"],
                        "relationships": ["appStoreVersion": .link("appStoreVersions", "OTHER")],
                    ]
                ])
        }
        await expectCode("releaseBlocked") { try await service.call("plan_submission", input) }
        #expect(await fixture.provider.writes.isEmpty)
    }
}
