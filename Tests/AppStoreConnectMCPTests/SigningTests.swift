import Foundation
import HTTPTypes
import Testing

@testable import AppStoreConnectMCP

/// Exercise sensitive inventory boundaries and signing-key isolation.
struct SigningTests {
    let fixture: Fixture
    let service: Service

    /// Start with empty team inventory and no real credentials.
    init() async throws {
        fixture = try Fixture()
        service = try fixture.service()
        for key in ["devices", "profiles", "certificates"] { await fixture.provider.set("/v1/" + key, []) }
    }

    /// Verify the actual Apple system CSR tool with a disposable RSA key.
    @Test func csr() async throws {
        let request = fixture.root.appendingPathComponent("synthetic.csr")
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        command.arguments = [
            "req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=Synthetic", "-keyout", "/dev/null", "-out",
            request.path,
        ]
        command.environment = [:]
        command.standardError = FileHandle.nullDevice
        try command.run()
        command.waitUntilExit()
        try #require(command.terminationStatus == 0)
        let args = fixture.selection.adding([
            "action": ["type": "createCertificate", "certificateType": "DEVELOPMENT", "csrPath": "synthetic.csr"]
        ])
        let plan = try await service.call("plan_signing_changes", args)
        #expect(plan["summary"]["csr"]["algorithm"] == "RSA")
        #expect(plan["summary"]["csr"]["bits"] == 2048)
        #expect(try !plan.serialized().contains("CERTIFICATE REQUEST"))
        var bytes = try Data(contentsOf: request)
        bytes[70] ^= 1
        #expect(throws: ServerError.self) { try SigningMaterial.csr(bytes) }
        try fixture.put("synthetic.csr", Data("-----BEGIN PRIVATE KEY-----".utf8))
        await expectCode("privateKeyForbidden") { try await service.call("apply_plan", plan.approval) }
        #expect(await fixture.provider.writes.isEmpty)
    }

    /// Readbacks match only the reviewed device and keep its identity private.
    @Test func register() async throws {
        let action: Payload = [
            "type": "registerDevice", "name": "Synthetic", "udid": "123456789-ABCDEF", "platform": "MAC_OS",
        ]
        let args = fixture.selection.adding(["action": action])
        let plan = try await service.call("plan_signing_changes", args)
        #expect(try !plan.serialized().contains(action["udid"].text))
        let file = try String(contentsOfFile: plan["planPath"].text, encoding: .utf8)
        #expect(!file.contains(action["udid"].text))
        await fixture.provider.onWrite { path, method, data, routes in
            #expect(method == .post && path == "/v1/devices")
            #expect(data.attributes == action.excluding(["type"]))
            let device = data.adding([
                "id": "DEVICE",
                "attributes": data.attributes.adding([
                    "status": "ENABLED", "model": "Mac", "deviceClass": "MAC", "addedDate": "2024-01-02T00:00:00Z",
                ]),
            ])
            routes[path] = [device]
            throw URLError(.networkConnectionLost)
        }
        let result = try await service.call("apply_plan", plan.approval)
        #expect(result["state"] == "complete")
        let next = try await service.call("plan_signing_changes", args)
        #expect(next["noOp"] == true)
        let publicState = try await service.call("get_provisioning_resources", [:])
        #expect(try !publicState.serialized().contains(action["udid"].text))
        #expect(publicState["devices"].array.first?["udidFingerprint"].text.count == 64)
        #expect(await fixture.provider.writes.count == 1)
    }

    /// An expired certificate or missing association never becomes a profile request.
    @Test func incompatibleProfile() async throws {
        await fixture.provider.set(
            "/v1/bundleIds/B", ["id": "B", "type": "bundleIds", "attributes": ["platform": "MAC_OS"]])
        let action: Payload = [
            "type": "createProfile", "name": "Synthetic", "profileType": "MAC_APP_STORE", "bundleId": "B",
            "certificateIds": ["C"], "deviceIds": [],
        ]
        await expectCode("incompatibleCertificate") {
            try await service.call("plan_signing_changes", fixture.selection.adding(["action": action]))
        }
        #expect(await fixture.provider.writes.isEmpty)
    }
}
