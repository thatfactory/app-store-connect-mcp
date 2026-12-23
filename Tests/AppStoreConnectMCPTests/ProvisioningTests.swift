import Foundation
import HTTPTypes
import Testing

@testable import AppStoreConnectMCP

/// Verify host authorization, immutability and recovery through a real domain.
struct ProvisioningTests {
    let fixture: Fixture
    let service: Service
    var input: Payload { fixture.selection.adding(["identifiers": ["com.test.app"]]) }
    let operation = "plan_provisioning_changes"
    let manifest: Payload = [
        "schemaVersion": 1,
        "primaryBundleId": ["name": "Test", "platform": "MAC_OS", "capabilities": [["capabilityType": "GAME_CENTER"]]],
        "additionalBundleIds": [],
    ]
    let bundle: Payload = [
        "id": "BUNDLE", "type": "bundleIds",
        "attributes": ["identifier": "com.test.app", "name": "Test", "platform": "MAC_OS"],
    ]

    /// Register an empty inventory and an exact two-step provisioning request.
    init() async throws {
        fixture = try Fixture()
        service = try fixture.service()
        try fixture.put("provisioning.json", manifest)
        await fixture.provider.set("/v1/bundleIds", [])
        await fixture.provider.onWrite { path, method, data, routes in
            #expect(method == .post)
            switch path {
            case "/v1/bundleIds":
                routes[path] = [data.adding(["id": "BUNDLE"])]
                routes[path + "/BUNDLE/bundleIdCapabilities"] = []
            case "/v1/bundleIdCapabilities":
                #expect(data["relationships"]["bundleId"]["data"]["id"] == "BUNDLE")
                routes["/v1/bundleIds/BUNDLE/bundleIdCapabilities"] = [data.adding(["id": "CAP"])]
            default: Issue.record("Unexpected mutation")
            }
            throw URLError(.networkConnectionLost)
        }
    }

    /// A dropped acknowledgement for each create is resolved through public reads only.
    @Test func reconcile() async throws {
        let plan = try await service.call(operation, input)
        #expect(plan["operations"].array.count == 2)
        let path = plan["planPath"].text
        let permissions = try FileManager.default.attributesOfItem(atPath: path)
        #expect(permissions[.posixPermissions] as? Int == 0o600)
        let disk = try Payload.parse(Data(contentsOf: URL(fileURLWithPath: path)))
        #expect(disk["operations"] == plan["operations"])
        let journal = try await service.call("apply_plan", plan.approval)
        #expect(journal["state"] == "complete")
        #expect(journal["operations"].array.map { $0["state"].text } == ["reconciled", "reconciled"])
        await expectCode("planConsumed") { try await service.call("apply_plan", plan.approval) }
        let next = try await service.call(operation, input)
        #expect(next["noOp"] == true)
        #expect(await fixture.provider.writes == ["/v1/bundleIds", "/v1/bundleIdCapabilities"])
    }

    /// Unknown outcomes block new planning until polling confirms the exact postcondition.
    @Test func delayedWrite() async throws {
        let plan = try await service.call(operation, input)
        let first = try #require(plan["operations"].array.first)
        let approved = plan.approval.adding(["operationIds": [first["id"]]])
        await fixture.provider.onWrite { _, _, _, _ in throw URLError(.timedOut) }
        let journal = try await service.call("apply_plan", approved)
        #expect(journal["state"] == "partial")
        #expect(journal["operations"].array.first?["state"] == "outcomeUnknown")
        await expectCode("reconciliationRequired") { try await service.call(operation, input) }
        await fixture.provider.set("/v1/bundleIds", [bundle])
        await fixture.provider.set("/v1/bundleIds/BUNDLE/bundleIdCapabilities", [])
        let status = try await service.call("get_operation_status", ["planId": plan["planId"], "poll": true])
        #expect(status["state"] == "complete")
        #expect(status["operations"].array.last?["state"] == "notStarted")
        let next = try await service.call(operation, input)
        #expect(next["operations"].array.count == 1)
        #expect(await fixture.provider.writes.count == 1)
    }

    /// A copied durable plan never confers execution rights after process restart.
    @Test func approvals() async throws {
        let plan = try await service.call(operation, input)
        let approved = plan.approval
        let last = try #require(plan["operations"].array.last)
        await expectCode("readOnly") { try await fixture.service([]).call("apply_plan", approved) }
        await expectCode("submissionDisabled") { try await service.invoke("submit_for_review", approved) }
        await expectCode("betaDistributionDisabled") {
            try await service.invoke("apply_testflight_distribution", approved)
        }
        await expectCode("unknownPlan") { try await fixture.service().call("apply_plan", approved) }
        await expectCode("approvalRequired") {
            try await service.invoke("apply_plan", approved.excluding(["authorization"]))
        }
        await expectCode("invalidApproval") {
            try await service.call("apply_plan", approved.adding(["operationIds": ["bad"]]))
        }
        await expectCode("missingDependency") {
            try await service.call("apply_plan", approved.adding(["operationIds": [last["id"]]]))
        }
        let wrong = Payload(String(repeating: "0", count: 64))
        await expectCode("stalePlan") { try await service.call("apply_plan", approved.adding(["digest": wrong])) }
        await fixture.provider.set("/v1/bundleIds", [bundle])
        await fixture.provider.set("/v1/bundleIds/BUNDLE/bundleIdCapabilities", [])
        await expectCode("stalePlan") { try await service.call("apply_plan", approved) }
        await fixture.provider.set("/v1/bundleIds", [])
        var changed = manifest
        changed["primaryBundleId"]["name"] = "Changed"
        try fixture.put("provisioning.json", changed)
        await expectCode("stalePlan") { try await service.call("apply_plan", approved) }
        #expect(await fixture.provider.writes.isEmpty)
    }

    /// Legacy operation and upload failures force operator reconciliation before planning.
    @Test(arguments: ["running", "partial", "malformed", "upload"]) func migration(_ variant: String) async throws {
        let id = UUID().uuidString.lowercased()
        let store = try JournalStore(fixture.root.path, id, roots: [fixture.parent.path])
        var previous: Payload = [
            "planId": Payload(id), "state": Payload(variant),
            "operations": [["id": "previous", "state": "inFlight", "approved": true]],
        ]
        if variant == "upload" { previous = ["sessionId": Payload(id), "stage": "reserved"] }
        if variant == "malformed" { previous = [:] }
        try store.save(previous)
        await expectCode("reconciliationRequired") { try await service.call(operation, input) }
        #expect(await fixture.provider.writes.isEmpty)
    }
}
