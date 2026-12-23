import CryptoKit
import Foundation
import HTTPTypes
import Testing

@testable import AppStoreConnectMCP

/// One ephemeral synthetic signing identity per test.
struct SigningLifecycleTests {
    let fixture: Fixture
    let service: Service
    let key = P256.Signing.PrivateKey().pemRepresentation
    let device: Payload = [
        "type": "devices", "id": "D",
        "attributes": [
            "name": "Simulator", "platform": "MAC_OS", "udid": "123456789-ABCDEF", "deviceClass": "MAC",
            "status": "ENABLED", "model": "Mac", "addedDate": "2024-01-02T00:00:00Z",
        ],
    ]
    let profile: Payload = [
        "type": "profiles", "id": "P",
        "attributes": [
            "name": "Synthetic", "platform": "MAC_OS", "profileType": "MAC_APP_DEVELOPMENT", "profileState": "ACTIVE",
            "uuid": "12345678-ABCD", "createdDate": "2024-01-02T00:00:00Z", "expirationDate": "2099-01-02T00:00:00Z",
        ],
        "relationships": [
            "bundleId": .link("bundleIds", "B"), "certificates": ["data": [["id": "C", "type": "certificates"]]],
            "devices": ["data": [["id": "D", "type": "devices"]]],
        ],
    ]
    let certificate: Payload = [
        "type": "certificates", "id": "C",
        "attributes": [
            "name": "Test", "certificateType": "DEVELOPMENT", "platform": "MAC_OS", "activated": true,
            "serialNumber": "A0B1", "expirationDate": "2099-01-02T00:00:00Z",
        ],
    ]

    /// Use the same injectable inventory as other signing tests.
    init() async throws {
        fixture = try Fixture()
        service = try fixture.service()
        for key in ["devices", "profiles", "certificates"] { await fixture.provider.set("/v1/" + key, []) }
    }

    /// The test pipes a short-lived fixture key through stdin and stores only the resulting public certificate or CSR.
    private func material(_ pem: String, certificate: Bool = false) throws -> Data {
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        command.arguments =
            ["req", "-new", "-key", "/dev/stdin", "-subj", "/CN=Synthetic"]
            + (certificate ? ["-x509", "-outform", "DER"] : [])
        command.environment = [:]
        let input = Pipe()
        let output = Pipe()
        command.standardInput = input
        command.standardOutput = output
        command.standardError = FileHandle.nullDevice
        try command.run()
        try input.fileHandleForWriting.write(contentsOf: Data(pem.utf8))
        try input.fileHandleForWriting.close()
        let bytes = try output.fileHandleForReading.readToEnd() ?? Data()
        command.waitUntilExit()
        try #require(command.terminationStatus == 0 && !bytes.isEmpty)
        return bytes
    }

    /// A concurrent certificate with a different public key cannot prove success.
    @Test(arguments: [true, false]) func uncertainCertificate(_ correct: Bool) async throws {
        try fixture.put("test.csr", material(key))
        let other = P256.Signing.PrivateKey().pemRepresentation
        let bytes = try material(correct ? key : other, certificate: true)
        var record = certificate
        record["attributes"]["certificateContent"] = Payload(bytes.base64EncodedString())
        let input = fixture.selection.adding([
            "action": ["type": "createCertificate", "certificateType": "DEVELOPMENT", "csrPath": "test.csr"]
        ])
        let plan = try await service.call("plan_signing_changes", input)
        await fixture.provider.onWrite { [record] path, method, data, routes in
            #expect(path == "/v1/certificates" && method == .post)
            #expect(data.attributes["certificateType"] == "DEVELOPMENT")
            routes[path] = [record]
            throw URLError(.networkConnectionLost)
        }
        let result = try await service.call("apply_plan", plan.approval)
        #expect(result["operations"].array.first?["state"].text == (correct ? "reconciled" : "outcomeUnknown"))
        #expect(await fixture.provider.writes.count == 1)
    }

    /// Stronger EC requests and malformed DER envelopes are distinguished.
    @Test func envelopes() throws {
        let request = try material(P384.Signing.PrivateKey().pemRepresentation)
        let value = try SigningMaterial.csr(request)
        #expect(value["curve"] == "secp384r1")
        #expect(!SigningMaterial.envelope(Data([48, 128, 0, 0])))
        #expect(!SigningMaterial.envelope(Data([48, 1, 1, 0])))
        #expect(SigningMaterial.envelope(Data([48, 1, 1])))
    }

    /// A revocation changes only the chosen certificate and profiles using it.
    @Test(arguments: [true, false]) func removal(_ revoke: Bool) async throws {
        await fixture.provider.set("/v1/certificates", [certificate])
        await fixture.provider.set("/v1/profiles", [profile])
        await fixture.provider.set("/v1/devices", [device])
        let action: Payload =
            revoke ? ["type": "revokeCertificate", "certificateId": "C"] : ["type": "deleteProfile", "profileId": "P"]
        let plan = try await service.call("plan_signing_changes", fixture.selection.adding(["action": action]))
        if revoke { #expect(plan["summary"]["affectedProfileIds"] == ["P"]) }
        let route = revoke ? "/v1/certificates/C" : "/v1/profiles/P"
        await fixture.provider.onWrite { [profile] path, method, _, routes in
            #expect(path == route && method == .delete)
            if revoke {
                routes["/v1/certificates"] = []
                var invalid = profile
                invalid["attributes"]["profileState"] = "INVALID"
                routes["/v1/profiles"] = [invalid]
            } else {
                routes["/v1/profiles"] = []
            }
            return .null
        }
        let result = try await service.call("apply_plan", plan.approval)
        #expect(result["state"] == "complete")
        #expect(await fixture.provider.writes == [route])
    }

    /// Create a profile for exactly one selected device among many.
    @Test func createProfile() async throws {
        await fixture.provider.set(
            "/v1/bundleIds/B", ["id": "B", "type": "bundleIds", "attributes": ["platform": "MAC_OS"]])
        await fixture.provider.set("/v1/certificates", [certificate])
        await fixture.provider.set("/v1/devices", [device, device.adding(["id": "OTHER"])])
        let action: Payload = [
            "type": "createProfile", "name": "Synthetic", "profileType": "MAC_APP_DEVELOPMENT", "bundleId": "B",
            "certificateIds": ["C"], "deviceIds": ["D"],
        ]
        let plan = try await service.call("plan_signing_changes", fixture.selection.adding(["action": action]))
        await fixture.provider.onWrite { [profile] path, method, data, routes in
            #expect(path == "/v1/profiles" && method == .post)
            #expect(data["relationships"] == profile["relationships"])
            routes[path] = [profile]
            return profile
        }
        let result = try await service.call("apply_plan", plan.approval)
        #expect(result["state"] == "complete")
    }

    /// The public result omits actual artifact bytes and output cannot overwrite anything.
    @Test func download() async throws {
        let bytes = try material(key, certificate: true)
        var record = certificate
        record["attributes"]["certificateContent"] = Payload(bytes.base64EncodedString())
        await fixture.provider.set("/v1/certificates/C", record)
        let file = fixture.root.appendingPathComponent("Synthetic.cer")
        let args: Payload = ["family": "certificate", "id": "C", "destination": Payload(file.path)]
        let result = try await service.call("download_signing_artifact", args)
        #expect(result["sha256"].text == bytes.sha256)
        #expect(try !result.serialized().contains(bytes.base64EncodedString()))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        await #expect(throws: ServerError.self) { try await service.call("download_signing_artifact", args) }
        let outside = args.adding(["destination": "/outside/test.cer"])
        await expectCode("unsafePath") { try await service.call("download_signing_artifact", outside) }
        #expect(await fixture.provider.writes.isEmpty)
    }
}
