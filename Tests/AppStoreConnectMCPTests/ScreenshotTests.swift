import Foundation
import HTTPTypes
import Testing

@testable import AppStoreConnectMCP

/// Exercise the compiled image decoder and isolated upload transport.
struct ScreenshotTests {
    private let part: Payload = [
        "method": "PUT", "url": "https://fixture.blobstore.apple.com/part?secret=SIGNED-PRIVATE",
        "requestHeaders": [["name": "Content-Type", "value": "image/png"]], "offset": 0, "length": 8,
    ]

    /// Use the same synthetic pixels as the 0.2.2 tests and packaged smoke.
    private func image(_ name: String) throws -> Data {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("screenshots/" + name)
        return try Data(contentsOf: path)
    }

    /// Reject mismatched extensions, incomplete images, LFS references and corrupted chunks.
    @Test(arguments: ["rgb.png", "rgb.jpg"]) func verifyPixels(_ name: String) throws {
        var data = try image(name)
        let value = try Screenshot.validate(data, name)
        #expect(value["sha256"].text == data.sha256)
        #expect(value["alpha"] == false)
        #expect(value["md5"].text.count == 32)
        #expect(throws: ServerError.self) { try Screenshot.validate(data, name + ".text") }
        #expect(throws: ServerError.self) { try Screenshot.validate(data.dropLast(), name) }
        #expect(throws: ServerError.self) {
            try Screenshot.validate(Data("version https://git-lfs.github.com/spec/v1".utf8), name)
        }
        if name == "rgb.png" {
            data[25] ^= 1
            #expect(throws: ServerError.self) { try Screenshot.validate(data, name) }
        }
    }

    /// Check range coverage, destination and header trust boundaries without resolving names.
    @Test func storageBoundary() throws {
        let parts = try StoragePart.parts([part], 8)
        #expect(parts.count == 1)
        #expect(throws: ServerError.self) { try StoragePart.parts([part, part], 16) }
        #expect(throws: ServerError.self) { try StoragePart.parts([part], 9) }
        for url in [
            "https://foo.blobstore.apple.com.invalid/path", "https://127.0.0.1/", "http://blobstore.apple.com/",
            "https://user@blobstore.apple.com/", "https://blobstore.apple.com:444/",
        ] {
            #expect(throws: ServerError.self) { try StoragePart.parts([part.adding(["url": Payload(url)])], 8) }
        }
        for name in ["Authorization", "Host", "Cookie", "Connection", "Content-Length", "Transfer-Encoding"] {
            let headers: Payload = [["name": Payload(name), "value": "unexpected"]]
            #expect(throws: ServerError.self) { try StoragePart.parts([part.adding(["requestHeaders": headers])], 8) }
        }
        for address in [
            "0.0.0.0", "127.0.0.1", "169.254.169.254", "10.0.0.1", "172.16.0.1", "192.168.9.9", "198.18.0.5",
            "::ffff:7f00:1", "::1", "fc00::1", "2001:db8::1", "2002::1",
        ] {
            #expect(!StoragePart.isPublic(address))
        }
        #expect(StoragePart.isPublic("17.0.0.1"))
    }

    /// Drop both acknowledgements, then verify the exact reservation and checksum by GET.
    @Test(arguments: ["complete", "sourceChanged", "checksumMismatch", "cancelled"]) func upload(_ outcome: String)
        async throws
    {
        let fixture = try Fixture()
        let original = try image("rgb.png")
        let identity = try Screenshot.validate(original, "rgb.png").adding(["path": "rgb.png"])
        try fixture.put("rgb.png", original)
        let members = "/v1/appScreenshotSets/SET/appScreenshots"
        let detail = "/v1/appScreenshots/IMAGE"
        await fixture.provider.set(
            "/v1/appScreenshotSets/SET",
            ["id": "SET", "type": "appScreenshotSets", "attributes": ["screenshotDisplayType": "APP_DESKTOP"]])
        await fixture.provider.set(members, [])
        let half = original.count / 2
        let operations: Payload = [
            part.adding(["offset": Payload(half), "length": Payload(original.count - half)]),
            part.adding(["length": Payload(half)]),
        ]
        await fixture.provider.onWrite { path, method, data, routes in
            if method == .post {
                #expect(path == "/v1/appScreenshots")
                var item = data.adding(["id": "IMAGE"])
                item["attributes"]["assetDeliveryState"] = ["state": "AWAITING_UPLOAD"]
                item["attributes"]["uploadOperations"] = operations
                routes[members] = [item]
                routes[detail] = item
            } else {
                #expect(method == .patch && path == detail)
                #expect(data.attributes["sourceFileChecksum"] == identity["md5"])
                var item = try #require(routes[detail])
                item["attributes"]["assetDeliveryState"] = ["state": "COMPLETE"]
                item["attributes"]["sourceFileChecksum"] =
                    outcome == "checksumMismatch" ? Payload(String(repeating: "0", count: 32)) : identity["md5"]
                routes[detail] = item
            }
            throw URLError(.networkConnectionLost)
        }
        let service = try fixture.service { part, source in
            #expect(source == original)
            #expect(part.request.headerFields[.authorization] == nil)
            if outcome == "sourceChanged" { try fixture.put("rgb.png", Data()) }
            if outcome == "cancelled" { throw CancellationError() }
        }
        let sender = Upload(
            root: fixture.root.path, roots: [fixture.parent.path], api: service.api, image: identity, setID: "SET",
            transfer: service.transfer)
        let id = UUID().uuidString.lowercased()
        do {
            let result = try await sender.start(id)
            #expect(result == "IMAGE" && outcome == "complete")
        } catch let failure as ServerError {
            #expect(failure.code == outcome && outcome != "complete")
        }
        let expectedWrites = ["cancelled", "sourceChanged"].contains(outcome) ? 1 : 2
        #expect(await fixture.provider.writes.count == expectedWrites)
        let journalURL = fixture.parent.appendingPathComponent(".appstore-connect-mcp/" + id + ".journal.json")
        let journal = try Data(contentsOf: journalURL)
        let body = String(decoding: journal, as: UTF8.self)
        #expect(!body.contains("SIGNED-PRIVATE") && !body.contains("apple.com"))
        let receipt = try Payload.parse(journal)
        #expect(receipt["screenshotId"] == "IMAGE")
        if expectedWrites == 2 { #expect(receipt["transferredOffsets"] == [Payload(half), 0]) }
    }
}
