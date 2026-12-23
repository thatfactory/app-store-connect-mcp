import Foundation
import Synchronization
import Testing

@testable import AppStoreConnectMCP

/// Controlled snapshots verify the planner's execution invariants independently of individual Apple resources.
struct PlanEngineTests {
    let fixture: Fixture
    let configuration: Configuration
    let initial: Snapshot

    /// Capture synthetic secrets and identity without provider requests.
    init() throws {
        fixture = try Fixture()
        let config = try fixture.service().config
        configuration = config
        let files = try RepositoryFiles(fixture.root.path, config.roots)
        initial = try Snapshot(
            files: files, account: "private-account", action: ["secret": "private-token"], family: "device",
            inventory: [:])
    }

    /// Reject changes to a secret, acting account, target or rules version, including during reconciliation.
    @Test(arguments: ["account", "action", "family"]) func stale(_ key: String) async throws {
        let engine = PlanEngine(configuration)
        let modified = Mutex(false)
        let files = try RepositoryFiles(fixture.root.path, configuration.roots)
        let changed = try Snapshot(
            files: files, account: key == "account" ? "other" : "private-account",
            action: ["secret": key == "action" ? "rotated" : "private-token"],
            family: key == "family" ? "profile" : "device", inventory: [:])
        let plan = try await engine.create { [initial] _ in modified.withLock { $0 } ? changed : initial }
        modified.withLock { $0 = true }
        await expectCode("stalePlan") { try await engine.apply(plan.approval, mode: "apply_plan") }
    }

    /// A valid digest is insufficient once the clock passes the approval window.
    @Test func expiry() async throws {
        let clock = Mutex(Date())
        let engine = PlanEngine(configuration, now: { clock.withLock { $0 } })
        let plan = try await engine.create { [initial] _ in initial }
        clock.withLock { $0 = $0.addingTimeInterval(901) }
        await expectCode("stalePlan") { try await engine.apply(plan.approval, mode: "apply_plan") }
    }

    /// Invalid graphs fail before any mutation or journal.
    @Test(arguments: ["missing", "cycle", "duplicate"]) func graph(_ type: String) async throws {
        let engine = PlanEngine(configuration)
        let first = Change(
            "signing", "first", .null, [:], scope: "one", identifier: "a",
            dependencies: type == "missing" ? ["missing"] : type == "cycle" ? ["b"] : []
        ) { _ in Issue.record("Unexpected dispatch") }
        let second = Change(
            "signing", "second", .null, [:], scope: "two", identifier: type == "duplicate" ? "a" : "b",
            dependencies: ["a"]
        ) { _ in Issue.record("Unexpected dispatch") }
        await expectCode("invalidPlan") {
            try await engine.create { [initial] _ in
                var snapshot = initial
                snapshot.changes = [first, second]
                return snapshot
            }
        }
    }

    /// Disk edits cannot change the approved request, and the durable intent must precede dispatch.
    @Test(arguments: ["unverified", "rejected", "concurrent", "complete"]) func partial(_ mode: String) async throws {
        let state = Mutex<Payload>(initial.remote)
        let count = Mutex(0)
        let location = Mutex("")
        let engine = PlanEngine(configuration)
        let first = Change(
            "signing", "first", .null, ["name": "private-value"], scope: "one", identifier: "a", sensitive: true
        ) { _ in
            count.withLock { $0 += 1 }
            let journal = try Payload.parse(Data(contentsOf: URL(fileURLWithPath: location.withLock { $0 })))
            #expect(journal["operations"].array.first?["state"] == "inFlight")
            if mode != "unverified" {
                state.withLock { value in
                    value["first"] = ["name": "private-value", "id": "ONE"]
                    if mode == "concurrent" { value["other"] = "unexpected" }
                }
            }
        }
        let second = Change(
            "signing", "second", .null, ["name": "ok"], scope: "two", identifier: "b", dependencies: ["a"]
        ) { _ in
            count.withLock { $0 += 1 }
            if mode == "rejected" { throw ServerError("permissionDenied", "Forbidden.", "rejected") }
            state.withLock { $0["second"] = ["name": "ok", "id": "TWO"] }
        }
        let plan = try await engine.create { [initial] proposing in
            var snapshot = initial
            snapshot.remote = state.withLock { $0 }
            if proposing { snapshot.changes = [second, first] }
            return snapshot
        }
        #expect(plan.approval["operationIds"] == ["a", "b"])
        let file = plan["planPath"].text
        let serialized = try String(contentsOfFile: file, encoding: .utf8)
        #expect(!serialized.contains("private-"))
        location.withLock { $0 = file.replacingOccurrences(of: ".plan.json", with: ".journal.json") }
        try Data("tampered".utf8).write(to: URL(fileURLWithPath: file))
        let result = try await engine.apply(plan.approval, mode: "apply_plan")
        #expect(result["state"].text == (mode == "complete" ? "complete" : "partial"))
        if mode == "concurrent" { #expect(result["operations"].array.first?["code"] == "concurrentChange") }
        if mode == "unverified" { #expect(result["operations"].array.first?["state"] == "outcomeUnknown") }
        if mode == "rejected" { #expect(result["operations"].array.last?["code"] == "permissionDenied") }
        #expect(count.withLock { $0 } == (mode == "complete" || mode == "rejected" ? 2 : 1))
        await expectCode("planConsumed") { try await engine.apply(plan.approval, mode: "apply_plan") }
    }

    /// Existing symbolic links cannot redirect state writes into an unrelated directory.
    @Test func unsafeDirectory() async throws {
        let location = fixture.parent.appendingPathComponent(".appstore-connect-mcp")
        try FileManager.default.createSymbolicLink(at: location, withDestinationURL: fixture.root)
        let engine = PlanEngine(configuration)
        await expectCode("unsafePath") { try await engine.create { [initial] _ in initial } }
    }
}
