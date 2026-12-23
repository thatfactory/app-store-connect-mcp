import CryptoKit
import Foundation
import HTTPTypes
import Testing

@testable import AppStoreConnectMCP

/// Exercise the TestFlight plan engine through the actual credential, request and journal boundaries.
final class BetaTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let provider = Provider()
    private let service: Service
    private let mobile: Payload = ["buildId": "build-ios", "platform": "IOS"]
    private let television: Payload = ["buildId": "build-tv", "platform": "TV_OS"]
    private let ordinary = "apply_plan"
    private let distribute = "apply_testflight_distribution"
    private var root: URL { folder.appendingPathComponent("AppStore") }

    /// Generate an ephemeral test key and route every HTTP request to a private fixture.
    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        service = try Self.connector(folder, provider: provider, beta: true)
        try save(
            "app.json",
            [
                "schemaVersion": 1,
                "app": ["bundleId": "com.example.synthetic", "appStoreId": "1234", "primaryLocale": "en-US"],
                "platforms": ["IOS", "TV_OS", "MAC_OS", "VISION_OS"], "localizations": ["en-US", "pt-BR"],
            ])
        try groups()
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Creating an external group always starts with the link disabled and a verified internal group.
    @Test func createExternalGroup() async throws {
        await provider.set("absent", true)
        #expect(await inventory()["group"] == .null)
        #expect(await link()["code"] == "betaGroupMissing")
        await provider.set("noInternal", true)
        #expect(await configuration()["code"] == "internalBetaGroupRequired")
        await provider.set("noInternal", false)
        try groups(["publicLink": ["enabled": true, "testerLimit": 10]])
        let plan = await configuration()
        let expected: Payload = ["name": "External Candidates", "isInternalGroup": false, "publicLinkEnabled": false]
        #expect(plan["operations"].array.first?["after"] == expected)
        #expect(await invoke(ordinary, approval(plan))["state"] == "complete")
        let writes = await provider.writes
        #expect(writes.first?["data"]["attributes"] == expected)
        #expect(writes.first?["data"]["relationships"]["app"] == .link("apps", "1234"))
        let second = await configuration()
        #expect(second["summary"]["groups"].array.first?["existing"]["id"] == "external")
        #expect(second["noOp"] == true)
        #expect(await link()["joinLink"] == .null)
        try groups(["groupId": "external"])
        await provider.set("renamed", true)
        #expect(await configuration()["code"] == "betaGroupIdentityMismatch")
        await provider.set("renamed", false)
        await provider.set("duplicate", true)
        #expect(await configuration()["code"] == "ambiguousBetaGroup")
        await provider.set("duplicate", false)
        await provider.set("internal", true)
        #expect(await configuration()["code"] == "internalBetaGroupCollision")
        #expect(await provider.writes.count == 1)
    }

    /// Redact sensitive details in persisted artifacts and keep omitted fields intact.
    @Test func selectiveMetadata() async throws {
        try save(
            "testflight/localizations/en-US.json",
            [
                "description": "Beta text", "feedbackEmail": ["env": "APPSTORE_TESTFLIGHT_FEEDBACK_EMAIL"],
            ])
        try save("testflight/review.json", ["contactEmail": ["env": "APPSTORE_REVIEW_EMAIL"]])
        try save("testflight/review-notes.txt", "Use the first screen.\n")
        let selection: Payload = ["groups": ["candidates"], "locales": ["en-US"], "review": true]
        #expect(await configuration(selection.adding(["locales": ["pt-BR"]]))["code"] == "invalidRepository")
        let plan = await configuration(selection)
        try #require(plan["operations"].array.count == 2, "\(plan["code"].text)")
        #expect(plan["operations"].array.allSatisfy { $0["sensitive"].enabled })
        let journal = await invoke(ordinary, approval(plan))
        #expect(journal["state"] == "complete")
        let path = plan["planPath"].text
        let serialized: Payload = [plan, journal, await inventory()]
        let text =
            try serialized.serialized() + String(contentsOfFile: path, encoding: .utf8)
            + String(
                contentsOfFile: path.replacingOccurrences(of: ".plan.json", with: ".journal.json"), encoding: .utf8)
        #expect(!text.contains("private-reviewer"))
        #expect(!text.contains("private-feedback"))
        #expect(!text.contains("obsolete@example"))
        #expect(!text.contains("FakeJoinCode"))
        #expect(await provider.linkReads == 0)
        #expect(await provider.locale["marketingUrl"] == "https://example.invalid")
        #expect(await provider.review["demoAccountRequired"] == true)
        #expect(await provider.review["notes"] == "Use the first screen.")
        #expect(await configuration(selection)["noOp"] == true)
    }

    /// Keep exact dependency order and reconcile a lost response by reading group membership.
    @Test func attachBuilds() async throws {
        try notes("iOS")
        try notes("tvOS")
        await provider.set("loseFirst", true)
        let selected: Payload = [
            "action": "attach", "builds": [mobile.adding(["autoNotifyEnabled": true]), television],
            "locales": ["en-US"],
        ]
        let plan = await distribution(selected)
        let builds = plan["summary"]["builds"].array
        try #require(builds.count == 2, "\(plan["code"].text)")
        #expect(builds[0]["version"] == "1.0")
        #expect(builds[0]["buildNumber"] == "42")
        #expect(builds[0]["audience"] == "APP_STORE_ELIGIBLE")
        #expect(builds[1]["platform"] == "TV_OS")
        let approved = approval(plan)
        #expect(await invoke(ordinary, approved)["code"] == "betaDistributionForbidden")
        let wrong = approved.adding(["digest": Payload(String(repeating: "0", count: 64))])
        #expect(await invoke(distribute, wrong)["code"] == "stalePlan")
        let entry = try #require(plan["operations"].array.first { $0["key"] == "build:build-ios:membership" })
        let partial = approved.adding(["operationIds": [entry["id"]]])
        #expect(await invoke(distribute, partial)["code"] == "missingDependency")
        let journal = await invoke(distribute, approved)
        #expect(journal["state"] == "complete")
        #expect(journal["operations"].array.first { $0.id == entry.id }?["state"] == "reconciled")
        let writes = await provider.writes
        #expect(
            writes.map { $0["path"].text } == [
                "PATCH /v1/betaBuildLocalizations/existing-note", "PATCH /v1/buildBetaDetails/build-ios-detail",
                "POST /v1/betaGroups/external/relationships/builds", "POST /v1/betaBuildLocalizations",
                "POST /v1/betaGroups/external/relationships/builds",
            ])
        let observations = journal["testflight"]["builds"].array
        try #require(observations.count == 2)
        #expect(observations[0]["waitingForReview"] == true)
        #expect(observations[0]["review"]["state"] == "WAITING_FOR_REVIEW")
        #expect(observations[0]["readyForTesters"] == false)
        #expect(observations[1]["inSelectedGroup"] == true)
        #expect(await distribution(["action": "submit", "build": mobile])["noOp"] == true)
        #expect(await distribution(selected)["noOp"] == true)
        #expect(await invoke(distribute, approved)["code"] == "planConsumed")
        #expect(await provider.writes.count == 5)
    }

    /// The prerelease platform determines the notes directory independently of the device family.
    @Test func otherPlatforms() async throws {
        let selections: Payload = [
            ["buildId": "build-mac", "platform": "MAC_OS"], ["buildId": "build-vision", "platform": "VISION_OS"],
            ["buildId": "build-ipad", "platform": "IOS"], ["buildId": "build-watch", "platform": "IOS"],
        ]
        for directory in ["macOS", "visionOS", "iOS"] {
            try notes(directory)
        }
        let args: Payload = ["action": "attach", "builds": selections, "locales": ["en-US"]]
        let plan = await distribution(args)
        let builds = plan["summary"]["builds"].array
        #expect(builds.map(\.id) == selections.array.map { $0["buildId"].text })
        #expect(builds.map { $0["platform"] } == selections.array.map { $0["platform"] })
        let journal = await invoke(distribute, approval(plan))
        #expect(journal["state"] == "complete")
        let notes = await provider.notes
        #expect(notes["build-mac"] == "Test macOS.")
        #expect(notes["build-vision"] == "Test visionOS.")
        #expect(notes["build-ipad"] == "Test iOS.")
        #expect(notes["build-watch"] == "Test iOS.")
        #expect(await distribution(args)["noOp"] == true)
    }

    /// Submission and notification have separate provider evidence, validation and approval gates.
    @Test func submitThenNotify() async throws {
        let submission: Payload = ["action": "submit", "build": mobile]
        #expect(await distribution(submission)["code"] == "betaBuildMembershipRequired")
        await provider.confirmMembership()
        let approved = approval(await distribution(submission))
        await provider.set("reject", true)
        let failed = await invoke(distribute, approved)
        #expect(failed["operations"].array.first?["state"] == "failed")
        #expect(failed["operations"].array.first?["validationErrors"] == [["code": "STATE_ERROR"]])
        #expect(try !failed.serialized().contains("FakeJoinCode"))
        #expect(await invoke(distribute, approved)["code"] == "planConsumed")
        await provider.set("reject", false)
        let submitted = await invoke(distribute, approval(await distribution(submission)))
        #expect(submitted["testflight"]["builds"].array.first?["waitingForReview"] == true)
        await provider.set("review", "APPROVED")
        await provider.set("external", "BETA_APPROVED")
        #expect(await inventory(["builds": [mobile]])["builds"].array.first?["readyForTesters"] == false)
        let notification: Payload = ["action": "notify", "build": mobile]
        let stale = await distribution(notification)
        await provider.set("notify", true)
        #expect(await invoke(distribute, approval(stale))["code"] == "stalePlan")
        #expect(await distribution(notification)["code"] == "betaNotificationBlocked")
        await provider.set("notify", false)
        let sent = await invoke(distribute, approval(await distribution(notification)))
        #expect(sent["testflight"]["builds"].array.first?["readyForTesters"] == true)
        #expect(await distribution(notification)["noOp"] == true)
    }

    /// Ambiguous writes block subsequent operations until the exact membership becomes observable.
    @Test func uncertainMembership() async {
        await provider.set("pending", true)
        let plan = await distribution(["action": "attach", "builds": [mobile, television]])
        let approved = approval(plan)
        let journal = await invoke(distribute, approved)
        #expect(journal["state"] == "partial")
        #expect(journal["operations"].array.map { $0["state"] } == ["outcomeUnknown", "notStarted"])
        #expect(await invoke(distribute, approved)["code"] == "planConsumed")
        #expect(await provider.writes.count == 1)
        await provider.confirmMembership()
        let status = await invoke("get_operation_status", ["planId": plan["planId"], "poll": true])
        #expect(status["operations"].array.first?["state"] == "reconciled")
        #expect(await provider.writes.count == 1)
        let remaining = await distribution(["action": "attach", "builds": [mobile, television]])
        #expect(remaining["operations"].array.count == 1)
    }

    /// A join URL is returned exclusively from its dedicated tool.
    @Test func publicEnrollment() async throws {
        let policy: Payload = ["action": "publicLink"]
        #expect(await distribution(policy)["code"] == "publicLinkUnmanaged")
        try groups(["publicLink": ["enabled": true, "testerLimit": 10]])
        let plan = await distribution(policy)
        #expect(try !plan.serialized().contains("FakeJoinCode"))
        #expect(try !plan.serialized().contains("unmanaged-old-build"))
        let journal = await invoke(distribute, approval(plan))
        #expect(journal["state"] == "complete")
        #expect(journal["testflight"]["group"]["publicLinkEnabled"] == true)
        #expect(await provider.linkReads == 0)
        #expect(await inventory()["builds"] == [])
        #expect(await link()["joinLink"] == "https://testflight.apple.com/join/FakeJoinCode")
        #expect(await provider.linkReads == 1)
        #expect(await distribution(policy)["noOp"] == true)
        try groups(["publicLink": ["enabled": false]])
        let disabled = await invoke(distribute, approval(await distribution(policy)))
        #expect(disabled["state"] == "complete")
        #expect(await provider.writes.last?["data"]["attributes"] == ["publicLinkEnabled": false])
        #expect(await link()["joinLink"] == .null)
    }

    /// Validate every required observation before a build can be attached.
    @Test(arguments: [
        ("expired", Payload.bool(true), "betaBuildBlocked"),
        ("processingState", Payload.string("PROCESSING"), "betaBuildBlocked"),
        ("buildAudienceType", Payload.string("INTERNAL_ONLY"), "betaBuildBlocked"),
        ("buildAudienceType", .null, "incompleteSnapshot"),
        ("usesNonExemptEncryption", .null, "betaBuildBlocked"),
        ("usesNonExemptEncryption", .bool(true), "betaBuildBlocked"),
        ("external", .string("UNRECOGNIZED"), "incompleteSnapshot"), ("app", .string("9999"), "wrongBuild"),
        ("platform", .string("TV_OS"), "wrongBuildPlatform"),
    ])
    func blockedBuild(field: String, value: Payload, code: String) async {
        await provider.set(field, value)
        let plan = await distribution(["action": "attach", "builds": [mobile]])
        #expect(plan["code"].text == code)
        #expect(await provider.writes.isEmpty)
    }

    /// Changing notes after approval requires a fresh plan.
    @Test func changedNotes() async throws {
        try notes("iOS")
        let plan = await distribution(["action": "attach", "builds": [mobile], "locales": ["en-US"]])
        try save("testflight/build-notes/iOS/1.0/en-US.txt", "Changed notes.")
        #expect(await invoke(distribute, approval(plan))["code"] == "stalePlan")
        #expect(await provider.writes.isEmpty)
    }

    /// Distribution plans cannot use a production or ordinary executor, even with other gates enabled.
    @Test func separatePermissions() async throws {
        let standard = await distribution(["action": "attach", "builds": [mobile]])
        #expect(await invoke("submit_for_review", approval(standard))["code"] == "betaDistributionForbidden")
        let blocked = try Self.connector(folder, provider: provider, beta: false)
        #expect(await invoke(distribute, approval(standard), using: blocked)["code"] == "betaDistributionDisabled")
        await provider.set("absent", true)
        let configuration = await configuration()
        #expect(await invoke(distribute, approval(configuration))["code"] == "invalidBetaDistributionApproval")
        #expect(await provider.writes.isEmpty)
    }

    // MARK: - Private

    /// Preserve the normal signing path while replacing only the network boundary.
    private static func connector(_ folder: URL, provider: Provider, beta: Bool) throws -> Service {
        let args =
            ["--allowed-root", folder.path, "--allow-writes", "--allow-submission"]
            + (beta ? ["--allow-beta-distribution"] : [])
        let config = try Configuration(
            args,
            environment: [
                "APP_STORE_KEY_ID": "TEST", "APP_STORE_ISSUER_ID": "issuer",
                "APP_STORE_PRIVATE_KEY": P256.Signing.PrivateKey().pemRepresentation,
                "APPSTORE_REVIEW_EMAIL": "private-reviewer@example.org",
                "APPSTORE_TESTFLIGHT_FEEDBACK_EMAIL": "private-feedback@example.org",
            ])
        return try Service(
            config: config, catalog: Catalog(),
            send: { request, body in
                let result = try await provider.send(request.method.rawValue, request.path ?? "", body)
                if result.has("errors") {
                    return (.init(status: .conflict), try result.encoded())
                }
                return (.init(status: .ok), try result.encoded())
            })
    }

    /// Send exact validated tool arguments and project safe failures to the MCP result shape.
    private func invoke(_ name: String, _ args: Payload, using alternate: Service? = nil) async -> Payload {
        let connector = alternate ?? service
        do {
            return try await connector.invoke(name, connector.catalog.arguments(name, args))
        } catch {
            return ServerError.safe(error).payload
        }
    }

    /// Save a selected repository file with no access to the caller's checkout.
    private func save(_ path: String, _ value: Payload) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = try value.string.map { Data($0.utf8) } ?? value.encoded()
        try bytes.write(to: file)
    }

    /// Declare an external group with optional link settings.
    private func groups(_ fields: Payload = [:]) throws {
        let group: Payload = ["name": "External Candidates"]
        try save("testflight/groups.json", ["schemaVersion": 1, "groups": ["candidates": group.adding(fields)]])
    }

    /// Configure one locale for the exact build train.
    private func notes(_ directory: String) throws {
        try save("testflight/build-notes/\(directory)/1.0/en-US.txt", Payload("Test \(directory).\n"))
    }

    /// Select a narrow group configuration.
    private func configuration(_ args: Payload = ["groups": ["candidates"]]) async -> Payload {
        await invoke("plan_testflight_configuration", args.adding(["root": Payload(root.path)]))
    }

    /// Bind one distribution action to the declared group key.
    private func distribution(_ args: Payload) async -> Payload {
        await invoke(
            "plan_testflight_distribution", args.adding(["root": Payload(root.path), "groupKey": "candidates"]))
    }

    /// Read the group without requesting a join link.
    private func inventory(_ fields: Payload = [:]) async -> Payload {
        await invoke("get_testflight_state", fields.adding(["root": Payload(root.path), "groupKey": "candidates"]))
    }

    /// Fetch only an explicitly requested public join URL.
    private func link() async -> Payload {
        await invoke("get_testflight_join_link", ["root": Payload(root.path), "groupKey": "candidates"])
    }

    /// Approve exactly the operation IDs and digest emitted by the selected plan.
    private func approval(_ plan: Payload) -> Payload {
        [
            "planId": plan["planId"], "digest": plan["digest"], "authorization": ["confirmedByHost": true],
            "operationIds": .array(plan["operations"].array.map { $0["id"] }),
        ]
    }

    /// Simulate provider pagination, delayed visibility, rejected submissions and lost responses.
    private actor Provider {
        private var values: Payload = [
            "processingState": "VALID", "buildAudienceType": "APP_STORE_ELIGIBLE", "usesNonExemptEncryption": false,
            "expired": false, "app": "1234", "external": "READY_FOR_BETA_SUBMISSION", "notify": false,
        ]
        private var group: Payload = [
            "name": "External Candidates", "isInternalGroup": false, "publicLinkEnabled": false,
            "publicLinkLimitEnabled": false, "publicLinkLimit": 250,
            "publicLink": "https://testflight.apple.com/join/FakeJoinCode",
        ]
        private var members = ["unmanaged-old-build"]
        private(set) var notes: [String: String] = ["build-ios": "Previous notes"]
        private(set) var locale: Payload = [
            "locale": "en-US", "description": "Old", "marketingUrl": "https://example.invalid",
        ]
        private(set) var review: Payload = [
            "contactEmail": "obsolete@example.org", "notes": "Old", "demoAccountRequired": true,
        ]
        private(set) var writes: [Payload] = []
        private(set) var linkReads = 0

        /// Alter one observation for a failure or reconciliation scenario.
        func set(_ field: String, _ value: Payload) {
            values[field] = value
        }

        /// Make an earlier write observable without sending another request.
        func confirmMembership() {
            members.append("build-ios")
        }

        /// Emulate all read and write endpoints exercised by this suite.
        func send(_ method: String, _ path: String, _ body: Data?) throws -> Payload {
            let url = try #require(URLComponents(string: path))
            let route = url.path
            if method == "GET" {
                return try get(route, url)
            }
            let data = try Payload.parse(#require(body))["data"]
            writes.append(["path": Payload(method + " " + route), "data": data])
            let build = data["relationships"]["build"]["data"].id
            let attributes = data.attributes
            switch route {
            case "/v1/betaGroups":
                values["absent"] = false
                group = group.adding(attributes)
            case "/v1/betaGroups/external": group = group.adding(attributes)
            case "/v1/betaGroups/external/relationships/builds":
                let identifier = try #require(data.array.first?.id)
                if values["pending"].enabled { throw URLError(.networkConnectionLost) }
                members.append(identifier)
                if values["loseFirst"].enabled && identifier == "build-ios" {
                    values["external"] = "WAITING_FOR_BETA_REVIEW"
                    values["review"] = "WAITING_FOR_REVIEW"
                    throw URLError(.networkConnectionLost)
                }
            case "/v1/betaAppReviewSubmissions":
                if values["reject"].enabled {
                    return ["errors": [["code": "STATE_ERROR", "detail": "FakeJoinCode"]]]
                }
                values["external"] = "WAITING_FOR_BETA_REVIEW"
                values["review"] = "WAITING_FOR_REVIEW"
            case "/v1/buildBetaNotifications": values["external"] = "IN_BETA_TESTING"
            case "/v1/buildBetaDetails/build-ios-detail": values["notify"] = attributes["autoNotifyEnabled"]
            case "/v1/betaAppReviewDetails/review": review = review.adding(attributes)
            case "/v1/betaAppLocalizations/existing-en": locale = locale.adding(attributes)
            case "/v1/betaBuildLocalizations/existing-note": notes["build-ios"] = attributes["whatsNew"].text
            case "/v1/betaBuildLocalizations": notes[build] = attributes["whatsNew"].text
            default:
                Issue.record("Unexpected synthetic write to \(route)")
                throw URLError(.badURL)
            }
            return ["data": data]
        }

        /// Return ordinary JSON API resource envelopes without accessing any provider.
        private func get(_ route: String, _ url: URLComponents) throws -> Payload {
            let app: Payload = ["app": .link("apps", "1234")]
            var selected = group
            if values["renamed"].enabled { selected["name"] = "Renamed" }
            if values["internal"].enabled { selected["isInternalGroup"] = true }
            let external = item("betaGroups", "external", selected, app)
            switch route {
            case "/v1/apps/1234":
                return ["data": item("apps", "1234", ["bundleId": "com.example.synthetic"])]
            case "/v1/apps/1234/betaGroups":
                if url.queryItems?.contains(where: { $0.name == "cursor" }) == true {
                    if values["absent"].enabled { return ["data": []] }
                    if values["duplicate"].enabled {
                        return ["data": [external, item("betaGroups", "duplicate", selected, app)]]
                    }
                    return ["data": [external]]
                }
                let first = item("betaGroups", "internal", ["name": "Internal", "isInternalGroup": true], app)
                return [
                    "data": values["noInternal"].enabled ? [] : [first],
                    "links": ["next": "/v1/apps/1234/betaGroups?cursor=next"],
                ]
            case "/v1/betaGroups/external":
                if url.queryItems?.contains(where: { $0.value?.split(separator: ",").contains("publicLink") == true })
                    == true
                {
                    linkReads += 1
                }
                return ["data": external]
            case "/v1/betaGroups/external/builds":
                return ["data": .array(members.map { item("builds", $0) })]
            case "/v1/apps/1234/betaAppLocalizations":
                let untouched = item(
                    "betaAppLocalizations", "untouched-fr", ["locale": "fr-FR", "description": "French"])
                return ["data": [item("betaAppLocalizations", "existing-en", locale), untouched]]
            case "/v1/apps/1234/betaAppReviewDetail": return ["data": item("betaAppReviewDetails", "review", review)]
            case "/v1/betaAppReviewSubmissions":
                if values["review"] == .null
                    || url.queryItems?.first(where: { $0.name == "filter[build]" })?.value != "build-ios"
                {
                    return ["data": []]
                }
                return [
                    "data": [
                        item(
                            "betaAppReviewSubmissions", "review-build-ios", ["betaReviewState": values["review"]],
                            ["build": .link("builds", "build-ios")])
                    ]
                ]
            default:
                guard route.hasPrefix("/v1/builds/"), let identifier = route.split(separator: "/").dropFirst(2).first
                else {
                    Issue.record("Unexpected synthetic read from \(route)")
                    throw URLError(.badURL)
                }
                return build(String(identifier), path: route)
            }
        }

        /// Distinguish exact platform, membership and notes for every build.
        private func build(_ identifier: String, path: String) -> Payload {
            if path.hasSuffix("/buildBetaDetail") {
                let detail: Payload = [
                    "autoNotifyEnabled": identifier == "build-ios" ? values["notify"] : false,
                    "externalBuildState": identifier == "build-ios" ? values["external"] : "READY_FOR_BETA_SUBMISSION",
                ]
                return ["data": item("buildBetaDetails", identifier + "-detail", detail)]
            }
            if path.hasSuffix("/betaBuildLocalizations") {
                guard let text = notes[identifier] else { return ["data": []] }
                let key = identifier == "build-ios" ? "existing-note" : "local-" + identifier
                let managed = item("betaBuildLocalizations", key, ["locale": "en-US", "whatsNew": Payload(text)])
                return [
                    "data": [
                        managed,
                        item("betaBuildLocalizations", "untouched", ["locale": "fr-FR", "whatsNew": "French"]),
                    ]
                ]
            }
            let platform =
                ["build-tv": "TV_OS", "build-mac": "MAC_OS", "build-vision": "VISION_OS"][identifier] ?? "IOS"
            let attributes = values.only(["processingState", "expired", "buildAudienceType", "usesNonExemptEncryption"])
                .adding(["version": "42"])
            let relationships: Payload = [
                "app": .link("apps", values["app"].text),
                "preReleaseVersion": .link("preReleaseVersions", "pre-release"),
            ]
            let train: Payload = [
                "version": "1.0", "platform": values.has("platform") ? values["platform"] : Payload(platform),
            ]
            return [
                "data": item("builds", identifier, attributes, relationships),
                "included": [item("preReleaseVersions", "pre-release", train)],
            ]
        }

        /// Build a test resource from identity, attributes and optional relationships.
        private func item(_ type: String, _ identifier: String, _ fields: Payload = [:], _ links: Payload = [:])
            -> Payload
        {
            ["type": Payload(type), "id": Payload(identifier), "attributes": fields, "relationships": links]
        }
    }
}
