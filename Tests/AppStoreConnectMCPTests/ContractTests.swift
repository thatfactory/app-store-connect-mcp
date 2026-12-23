import Foundation
import Testing

@testable import AppStoreConnectMCP

/// Keep request fixtures and privileged operation choices tied to the pinned Apple contract.
struct ContractTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let schema = Result {
        try JSONDecoder().decode(Payload.self, from: bytes("contracts/apple-openapi.json"))
    }
    private static let requests = [
        "AppAvailabilityV2CreateRequest",
        "AppInfoLocalizationCreateRequest",
        "AppPriceScheduleCreateRequest",
        "AppScreenshotCreateRequest",
        "AppScreenshotSetCreateRequest",
        "AppStoreReviewDetailCreateRequest",
        "AppStoreVersionCreateRequest",
        "AppStoreVersionLocalizationCreateRequest",
        "BetaAppLocalizationCreateRequest",
        "BetaAppLocalizationUpdateRequest",
        "BetaAppReviewDetailUpdateRequest",
        "BetaAppReviewSubmissionCreateRequest",
        "BetaBuildLocalizationCreateRequest",
        "BetaBuildLocalizationUpdateRequest",
        "BetaGroupBuildsLinkagesRequest",
        "BetaGroupCreateRequest",
        "BetaGroupUpdateRequest",
        "BuildBetaDetailUpdateRequest",
        "BuildBetaNotificationCreateRequest",
        "BundleIdCapabilityCreateRequest",
        "BundleIdCreateRequest",
        "CertificateCreateRequest",
        "DeviceCreateRequest",
        "ProfileCreateRequest",
        "ReviewSubmissionCreateRequest",
        "ReviewSubmissionItemCreateRequest",
    ]

    /// Detect changes to the exact reviewed excerpt or its version.
    @Test func contractChecksum() throws {
        let provenance = try Payload.parse(Self.bytes("contracts/provenance.json"))
        let data = try Self.bytes("contracts/apple-openapi.json")
        #expect(data.sha256 == provenance["excerptSha256"].text)
        #expect(try Self.schema.get()["info"]["version"] == provenance["version"])
        #expect(provenance["extraction"] == "Scripts/ExtractContract.swift")
        #expect(
            FileManager.default.fileExists(atPath: Self.root.appendingPathComponent(provenance["extraction"].text).path)
        )
    }

    /// The excerpt must provide every schema it references.
    @Test func referenceClosure() throws {
        let schema = try Self.schema.get()
        var pending = [schema]
        while let value = pending.popLast() {
            if let pointer = value["$ref"].string {
                let segments = pointer.split(separator: "/")
                #expect(segments.first == "#")
                #expect(segments.dropFirst().reduce(schema) { $0[String($1)] } != .null, "\(pointer)")
            }
            pending.append(contentsOf: value.array)
            pending.append(contentsOf: value.object.values)
        }
    }

    /// App bootstrap is manual even when bundle identifiers can be registered.
    @Test func appCreationIsManual() throws {
        let contract = try Self.schema.get()
        #expect(!contract["paths"]["/v1/apps"].has("post"))
        #expect(contract["paths"]["/v1/bundleIds"].has("post"))
        #expect(contract["components"]["schemas"]["BundleIdPlatform"]["enum"] == ["IOS", "MAC_OS", "UNIVERSAL"])
    }

    /// Screenshot reservations rely on an exact set relationship and order endpoint.
    @Test func screenshotRelationships() throws {
        let contract = try Self.schema.get()
        let paths = contract["paths"]
        #expect(paths["/v2/appAvailabilities"].has("post"))
        #expect(paths["/v1/appScreenshotSets/{id}/relationships/appScreenshots"].has("patch"))
        #expect(paths["/v1/appStoreVersionLocalizations/{id}/appScreenshotSets"].has("get"))
        let create = contract["components"]["schemas"]["AppScreenshotCreateRequest"]["properties"]["data"]["properties"]
        #expect(create["attributes"]["required"] == ["fileName", "fileSize"])
        #expect(create["relationships"]["required"] == ["appScreenshotSet"])
    }

    /// Submission requires its own relationship and explicit boolean transition.
    @Test func submissionWorkflow() throws {
        let contract = try Self.schema.get()
        #expect(contract["paths"]["/v1/reviewSubmissions"].has("post"))
        #expect(contract["paths"]["/v1/reviewSubmissionItems"].has("post"))
        let update = contract["components"]["schemas"]["ReviewSubmissionUpdateRequest"]["properties"]["data"]
        #expect(update["properties"]["attributes"]["properties"]["submitted"]["type"] == "boolean")
    }

    /// Configuration and external distribution cannot share a write executor.
    @Test func testFlightAuthorization() throws {
        let policy = try Payload.parse(Self.bytes("contracts/operation-policy.json"))
        let configuration = policy["testflightConfiguration"]
        let distribution = policy["testflightDistribution"]
        #expect(configuration["executor"] == "apply_plan")
        #expect(distribution["executor"] == "apply_testflight_distribution")
        #expect(distribution["requiresFlags"] == ["--allow-writes", "--allow-beta-distribution"])
        let ordinary = configuration["allowedOperations"].strings
        let separate = distribution["allowedOperations"].strings
        #expect(ordinary.contains("POST /v1/betaGroups"))
        #expect(separate.contains("POST /v1/betaGroups/{id}/relationships/builds"))
        #expect(Set(ordinary).isDisjoint(with: separate))
        try verifyOperations(ordinary + separate)
        #expect(try !Self.schema.get()["paths"]["/v1/betaGroups/{id}"].has("delete"))
    }

    /// Generic territory reconciliation cannot use the pre-order mutation endpoints.
    @Test func availabilityPolicy() throws {
        let policy = try Payload.parse(Self.bytes("contracts/operation-policy.json"))
        let availability = policy["genericAvailabilityMutation"]
        let orders = policy["preOrderMutation"]
        #expect(availability["enabled"] == false)
        #expect(availability["allowedOperations"] == [])
        #expect(availability["fallback"] == "manualActionRequired")
        #expect(orders["enabled"] == false)
        #expect(
            orders["documentedOperations"] == ["POST /v2/appAvailabilities", "PATCH /v1/territoryAvailabilities/{id}"])
        try verifyOperations(orders["documentedOperations"].strings)
    }

    /// A renamed or removed fixture cannot silently drop a request from the test matrix.
    @Test func fixtureInventory() throws {
        let names = try FileManager.default.contentsOfDirectory(
            atPath: Self.root.appendingPathComponent("Tests/contracts").path)
        #expect(names.filter { $0.hasSuffix("Request.json") }.sorted() == Self.requests.map { $0 + ".json" }.sorted())
    }

    /// Match each valid and invalid fixture against its referenced request shape.
    @Test(arguments: requests)
    func requestShape(name: String) throws {
        let fixture = try Payload.parse(Self.bytes("Tests/contracts/\(name).json"))
        let schemas = try Self.schema.get()["components"]["schemas"]
        let rule = try #require(schemas.object[name])
        #expect(fixture["schema"].text == name)
        #expect(accepts(fixture["valid"], rule: rule, schemas: schemas))
        #expect(!accepts(fixture["invalid"], rule: rule, schemas: schemas))
    }

    // MARK: - Private

    /// Read repository fixtures independently of the test runner's working directory.
    private static func bytes(_ relative: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent(relative))
    }

    /// Every policy entry must name a selected HTTP method and endpoint.
    private func verifyOperations(_ operations: [String]) throws {
        let paths = try Self.schema.get()["paths"]
        for operation in operations {
            let pair = operation.split(separator: " ", maxSplits: 1)
            try #require(pair.count == 2)
            #expect(paths[String(pair[1])].has(pair[0].lowercased()), "\(operation)")
        }
    }

    /// Validate the structural subset exercised by the request fixtures.
    private func accepts(_ value: Payload, rule: Payload, schemas: Payload) -> Bool {
        if let reference = rule["$ref"].text.split(separator: "/").last {
            guard let pointer = schemas.object[String(reference)] else {
                return false
            }
            return accepts(value, rule: pointer, schemas: schemas)
        }
        if rule.has("enum"), !rule["enum"].array.contains(value) {
            return false
        }
        switch rule["type"].text {
        case "object":
            guard value.isObject, rule["required"].strings.allSatisfy(value.has) else {
                return false
            }
            return value.object.allSatisfy { field, item in
                guard let property = rule["properties"].object[field] else {
                    return false
                }
                return accepts(item, rule: property, schemas: schemas)
            }
        case "array":
            return value.isArray && value.array.allSatisfy { accepts($0, rule: rule["items"], schemas: schemas) }
        case "integer": return value.integer != nil
        case "boolean": return value.isBool
        case "string": return value.string != nil
        case "number":
            if case .number = value {
                return true
            }
            return false
        case "": return true
        default: return false
        }
    }
}
