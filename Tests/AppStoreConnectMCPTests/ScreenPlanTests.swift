import Foundation
import HTTPTypes
import Synchronization
import Testing

@testable import AppStoreConnectMCP

/// Exercise the desktop screenshot planner and its execution against an isolated mutable album.
struct ScreenPlanTests {
    /// Complete size and checksum identify remote bytes even when filenames differ.
    @Test func checksumMatch() throws {
        let planner = planner()
        #expect(try planner.changes(album([1]), [source(1)], false).isEmpty)
        let missing: Payload = ["images": [remote(1).adding(["md5": .null])]]
        #expect(throws: ServerError.self) { try planner.changes(missing, [source(1)], false) }
    }

    /// Keep every verified extra in the exact relationship order.
    @Test func orderOnly() throws {
        let changes = try planner().changes(album([1, 2, 3]), [source(2), source(1)], false)
        #expect(changes.count == 1)
        let operation = try #require(changes.first?.review)
        #expect(operation["kind"] == "update")
        #expect(operation["after"] == [["id": "2"], ["id": "1"], ["id": "3"]])
    }

    /// A reused filename cannot hide changed bytes or authorize removing an extra.
    @Test func changedContent() throws {
        let desired = source(2)
        let changes = try planner().changes(album([1]), [desired], false)
        #expect(changes.map { $0.review["kind"] } == ["create", "update"])
        #expect(changes.last?.review["after"] == [desired, ["id": "1"]])
    }

    /// Identical bytes in distinct localizations require independent sets and uploads.
    @Test func sharedSources() throws {
        let languages = ["en-US", "de-DE", "fr-FR", "ja", "pt-BR"]
        let changes = try languages.flatMap { try planner($0).changes(.null, [source(1)], false) }
        #expect(changes.count == 15)
        #expect(Set(changes.map(\.id)).count == 15)
        for change in changes where change.review["kind"] == "update" {
            #expect(change.dependencies.count == 2)
        }
    }

    /// A full set requires an explicitly approved early removal. A spare slot allows upload first.
    @Test func replacementDependencies() throws {
        let full = try planner().changes(album(Array(1...10)), [source(20)], true)
        try #require(full.count == 12)
        #expect(full[0].review["kind"] == "remove")
        #expect(full[0].review["after"]["temporaryGap"] == true)
        #expect(full[1].review["kind"] == "create")
        #expect(full[1].dependencies.contains(full[0].id))
        #expect(full.filter { $0.review["kind"] == "remove" }.count == 10)
        let spare = try planner().changes(album([1]), [source(2)], true)
        try #require(spare.count == 3)
        #expect(spare[0].review["kind"] == "create")
        #expect(spare[1].review["kind"] == "remove")
        #expect(spare[1].dependencies.contains(spare[0].id))
    }

    /// Only explicit replacement clears existing desktop images.
    @Test func emptySelections() throws {
        let changes = try planner().changes(album([1, 2]), [], true)
        #expect(changes.filter { $0.review["kind"] == "remove" }.count == 2)
        #expect(changes.last?.review["after"] == [])
        #expect(try planner().changes(album([1]), [], false).isEmpty)
        #expect(try planner().changes(.null, [], true).isEmpty)
    }

    /// Fail closed on pending bytes, an overfull order or repeated source identity.
    @Test func unsuitableAlbums() throws {
        let pending: Payload = ["images": [remote(1).adding(["state": "AWAITING_UPLOAD"])]]
        let planner = planner()
        #expect(throws: ServerError.self) { try planner.changes(pending, [source(2)], false) }
        #expect(throws: ServerError.self) { try planner.changes(album(Array(1...10)), [source(20)], false) }
        #expect(throws: ServerError.self) { try planner.changes(.null, [source(1), source(1)], true) }
    }

    /// Reconcile lost set creation, verify one transfer and make a repeated plan a no-op.
    @Test func createAndReconcile() async throws {
        let sync = try await Sync(.lostSet)
        let proposal = try await sync.plan()
        #expect(proposal["operations"].array.count == 3)
        let result = try await sync.apply(proposal)
        #expect(result["state"] == "complete")
        #expect(result["operations"].array.first?["state"] == "reconciled")
        #expect(sync.bytes == sync.source.count)
        let writes = await sync.fixture.provider.writes
        #expect(writes == ["/v1/appScreenshotSets", "/v1/appScreenshots", Sync.detail, Sync.order])
        #expect(try await sync.plan()["noOp"] == true)
        #expect(await sync.fixture.provider.writes == writes)
    }

    /// Bind approval to the selected originals before creating any remote resources.
    @Test func changedSource() async throws {
        let sync = try await Sync()
        let proposal = try await sync.plan()
        try sync.fixture.put("assets/other.jpg", Sync.sample("rgb.jpg"))
        try sync.manifest("merge", ["assets/other.jpg"])
        await expectCode("stalePlan") { try await sync.apply(proposal) }
        #expect(await sync.fixture.provider.writes.isEmpty)
    }

    /// Keep a failed upload reservation without issuing a commit, order or duplicate reservation.
    @Test func failedTransfer() async throws {
        let sync = try await Sync(.failedTransfer)
        let result = try await sync.apply(sync.plan())
        #expect(result["state"] == "partial")
        #expect(try await sync.images().count == 1)
        await expectCode("screenshotEquivalenceUnknown") { try await sync.plan() }
        #expect(await sync.fixture.provider.writes == ["/v1/appScreenshotSets", "/v1/appScreenshots"])
    }

    /// Disallow both transfer and verification for an image with a contradictory set parent.
    @Test func wrongParent() async throws {
        let sync = try await Sync(.wrongParent)
        #expect(try await sync.apply(sync.plan())["state"] == "partial")
        #expect(sync.bytes == 0)
        await expectCode("wrongParent") { try await sync.plan() }
    }

    /// Reorder without retransmission and remove only the explicitly approved extra.
    @Test func reorderThenReplace() async throws {
        let sync = try await Sync()
        #expect(try await sync.apply(sync.plan())["state"] == "complete")
        let current = try await sync.images()
        let original = try #require(current.first)
        await sync.set([Sync.extra(original), original])
        let merge = try await sync.plan()
        #expect(merge["operations"].array.count == 1)
        #expect(try await sync.apply(merge)["state"] == "complete")
        #expect(try await sync.images().map(\.id) == ["IMAGE", "UNOWNED"])
        try sync.manifest("replace")
        let replacement = try await sync.plan()
        let removals = replacement["operations"].array.filter { $0["kind"] == "remove" }
        #expect(removals.map { $0["before"].id } == ["UNOWNED"])
        #expect(try await sync.apply(replacement)["state"] == "complete")
        #expect(try await sync.images().map(\.id) == ["IMAGE"])
        #expect(sync.bytes == sync.source.count)
    }

    /// A concurrent addition cannot be silently reordered after an upload.
    @Test func concurrentAddition() async throws {
        let sync = try await Sync(.concurrent)
        let result = try await sync.apply(sync.plan())
        #expect(result["state"] == "partial")
        let operations = result["operations"].array
        try #require(operations.count == 3)
        #expect(operations[1]["state"] == "outcomeUnknown")
        #expect(await !sync.fixture.provider.writes.contains(Sync.order))
    }

    /// Stop before deletion if the remote checksum changes after approval.
    @Test func staleReplacement() async throws {
        let sync = try await Sync()
        #expect(try await sync.apply(sync.plan())["state"] == "complete")
        try sync.manifest("replace", [])
        let approved = try await sync.plan()
        let prior = await sync.fixture.provider.writes
        let images = try await sync.images()
        var changed = try #require(images.first)
        changed["attributes"]["sourceFileChecksum"] = Payload(String(repeating: "b", count: 32))
        await sync.set([changed])
        await expectCode("stalePlan") { try await sync.apply(approved) }
        #expect(await sync.fixture.provider.writes == prior)
    }

    /// Removing a manifest from source control leaves an existing set unmanaged.
    @Test func missingManifest() async throws {
        let sync = try await Sync()
        #expect(try await sync.apply(sync.plan())["state"] == "complete")
        try FileManager.default.removeItem(at: sync.fixture.root.appendingPathComponent(Sync.file))
        #expect(try await sync.plan()["noOp"] == true)
        #expect(try await sync.images().map(\.id) == ["IMAGE"])
    }

    // MARK: - Private

    /// Construct a planner for pure change calculations without an account or filesystem root.
    private func planner(_ locale: String = "en-US") -> ScreenPlan {
        ScreenPlan(
            locale: locale, localeID: locale, root: "", roots: [], api: ASCClient([:]),
            transfer: { _, _ in Issue.record("Unexpected transfer") })
    }

    /// Assign distinct deterministic byte identities to a common filename.
    private func source(_ id: Int) -> Payload {
        let token = String(id)
        return [
            "path": "assets/en-US/same.png", "size": Payload(100 + id),
            "sha256": Payload(String(repeating: "0", count: 64 - token.count) + token),
            "md5": Payload(String(repeating: "0", count: 32 - token.count) + token),
        ]
    }

    /// Represent one complete image returned by the destination.
    private func remote(_ id: Int) -> Payload {
        source(id).only(["size", "md5"]).adding(["id": Payload(String(id)), "name": "same.png", "state": "COMPLETE"])
    }

    /// Preserve the order of remote image identities.
    private func album(_ ids: [Int]) -> Payload {
        ["id": "SET", "localeId": "en-US", "images": .array(ids.map(remote))]
    }

    /// Execute validated tools through the real adapter with deterministic provider state.
    private final class Sync: Sendable {
        /// Select the provider boundary where this scenario diverges.
        enum Scenario { case normal, lostSet, wrongParent, failedTransfer, concurrent }
        static let file = "versions/macOS/1.0/localizations/en-US/screenshots.json"
        static let sets = "/v1/appStoreVersionLocalizations/LOCALE/appScreenshotSets"
        static let parent = "/v1/appScreenshotSets/SET"
        static let members = parent + "/appScreenshots"
        static let order = parent + "/relationships/appScreenshots"
        static let detail = "/v1/appScreenshots/IMAGE"
        let fixture: Fixture
        let source: Data
        let service: Service
        var bytes: Int { counter.bytes.withLock { $0 } }

        /// Prevent real transfers and require a single approved source.
        init(_ scenario: Scenario = .normal) async throws {
            fixture = try Fixture()
            source = try Self.sample("rgb.png")
            let count = Counter()
            service = try fixture.service { [source] _, data in
                if scenario == .failedTransfer { throw ServerError("syntheticFailure", "Synthetic transfer failed.") }
                #expect(data == source)
                count.bytes.withLock { $0 += data.count }
            }
            counter = count
            try fixture.put("assets/screen.png", source)
            try fixture.put(
                "app.json",
                [
                    "schemaVersion": 1,
                    "app": ["appStoreId": "123", "bundleId": "com.test.app", "primaryLocale": "en-US"],
                    "platforms": ["MAC_OS"], "localizations": ["en-US"],
                ])
            try fixture.put(
                "versions/macOS/1.0/version.json", ["schemaVersion": 1, "platform": "MAC_OS", "versionString": "1.0"])
            try manifest("merge")
            let provider = fixture.provider
            await provider.set(
                "/v1/apps/123", ["id": "123", "type": "apps", "attributes": ["bundleId": "com.test.app"]])
            await provider.set(
                "/v1/apps/123/appStoreVersions",
                [
                    [
                        "id": "VERSION", "type": "appStoreVersions",
                        "attributes": [
                            "platform": "MAC_OS", "versionString": "1.0", "appVersionState": "PREPARE_FOR_SUBMISSION",
                        ],
                    ]
                ])
            await provider.set(
                "/v1/appStoreVersions/VERSION/appStoreVersionLocalizations",
                [
                    [
                        "id": "LOCALE", "type": "appStoreVersionLocalizations", "attributes": ["locale": "en-US"],
                    ]
                ])
            await provider.set(Self.sets, [])
            await provider.onWrite { path, method, data, routes in
                try Self.write(scenario, path, method, data, &routes)
            }
        }

        /// Isolate the byte count captured by the transfer closure from the service's lifetime.
        private final class Counter: Sendable { let bytes = Mutex(0) }
        private let counter: Counter

        /// Load an existing RGB fixture from the Swift package checkout.
        static func sample(_ name: String) throws -> Data {
            let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            return try Data(contentsOf: path.appendingPathComponent("screenshots/" + name))
        }

        /// Include only explicitly selected local images.
        func manifest(_ mode: String, _ names: [String] = ["assets/screen.png"]) throws {
            try fixture.put(Self.file, ["mode": Payload(mode), "sets": ["APP_DESKTOP": Payload(names)]])
        }

        /// Select the sole editable desktop version.
        func plan() async throws -> Payload {
            try await service.call(
                "plan_screenshot_changes",
                fixture.selection.adding(["platform": "macOS", "version": "1.0", "locales": ["en-US"]]))
        }

        /// Execute only the operation IDs under review.
        func apply(_ proposal: Payload) async throws -> Payload {
            try await service.call("apply_plan", proposal.approval)
        }

        /// Re-read provider state through its public collection.
        func images() async throws -> [Payload] {
            try await service.api.list(Self.members)
        }

        /// Simulate an independent remote edit to members and their ordered relationships.
        func set(_ images: [Payload]) async {
            await fixture.provider.set(Self.members, .array(images))
            await fixture.provider.set(Self.order, Self.links(images))
        }

        /// Create one unowned member with a distinct byte identity.
        static func extra(_ source: Payload) -> Payload {
            var image = source.adding(["id": "UNOWNED"])
            image["attributes"]["sourceFileChecksum"] = Payload(String(repeating: "a", count: 32))
            return image
        }

        /// Preserve the provider's relationship ordering.
        private static func links(_ images: [Payload]) -> Payload {
            .array(images.map { $0.only(["type", "id"]) })
        }

        /// Commit simulated provider state before dropping a response or exposing concurrent edits.
        private static func write(
            _ scenario: Scenario, _ path: String, _ method: HTTPRequest.Method, _ data: Payload,
            _ routes: inout [String: Payload]
        ) throws -> Payload {
            if path == "/v1/appScreenshotSets", method == .post {
                let set = data.adding(["id": "SET"])
                routes[sets] = [set]
                routes[parent] = set
                routes[members] = []
                routes[order] = []
                if scenario == .lostSet { throw URLError(.networkConnectionLost) }
                return set
            }
            var images = routes[members]?.array ?? []
            var response: Payload = .null
            if path == "/v1/appScreenshots", method == .post {
                var image = data.adding(["id": "IMAGE"])
                image["attributes"]["assetDeliveryState"] = ["state": "AWAITING_UPLOAD"]
                image["attributes"]["uploadOperations"] = [
                    [
                        "method": "PUT", "offset": 0, "length": data.attributes["fileSize"],
                        "url": "https://fixture.blobstore.apple.com/synthetic", "requestHeaders": [],
                    ]
                ]
                if scenario == .wrongParent {
                    image["relationships"]["appScreenshotSet"] = .link("appScreenshotSets", "OTHER")
                }
                images.append(image)
                routes[detail] = image
                response = image
            } else if path == detail, method == .patch {
                var image = try #require(routes[detail])
                image["attributes"]["sourceFileChecksum"] = data.attributes["sourceFileChecksum"]
                image["attributes"]["assetDeliveryState"] = ["state": "COMPLETE"]
                routes[detail] = image
                images = scenario == .concurrent ? [extra(image), image] : [image]
                response = image
            } else if path == order, method == .patch {
                images = try data.array.map { target in try #require(images.first { $0.id == target.id }) }
            } else if path == "/v1/appScreenshots/UNOWNED", method == .delete {
                images.removeAll { $0.id == "UNOWNED" }
            } else {
                Issue.record("Unexpected screenshot write \(path)")
                throw URLError(.unsupportedURL)
            }
            routes[members] = .array(images)
            routes[order] = links(images)
            return response
        }
    }
}
