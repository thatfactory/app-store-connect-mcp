import CryptoKit
import Foundation
import HTTPTypes
import HTTPTypesFoundation
import Synchronization
import Testing

@testable import AppStoreConnectMCP

/// Verify provider behavior under malformed, slow and partially successful responses.
struct TransportTests {
    /// Validate the Foundation bridge used for streamed requests with a JSON body.
    @Test func foundationBridge() throws {
        let url = try ASCClient.url("/v1/apps?filter%5BbundleId%5D=com.test.app")
        var typed = HTTPRequest(method: .patch, url: url)
        typed.headerFields[.contentType] = "application/json"
        var native = try #require(URLRequest(httpRequest: typed))
        native.httpBody = Data("{}".utf8)
        #expect(native.url == url)
        #expect(native.httpMethod == "PATCH")
        #expect(native.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let incoming = try #require(
            HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "1"]))
        let response = try #require(incoming.httpResponse)
        #expect(response.status == .tooManyRequests)
        #expect(response.headerFields[.retryAfter] == "1")
    }

    /// Signing works with both supported credential names and escaped newlines.
    @Test func teamToken() async throws {
        let key = P256.Signing.PrivateKey()
        let escaped = key.pemRepresentation.replacingOccurrences(of: "\n", with: "\\n")
        let aliases = ["APP_STORE_ISSUER_ID": "issuer", "APP_STORE_KEY_ID": "KEY", "APP_STORE_PRIVATE_KEY": escaped]
        let primary = [
            "APPSTORE_CONNECT_API_KEY_ID": "KEY", "APPSTORE_CONNECT_API_ISSUER_ID": "issuer",
            "APPSTORE_CONNECT_API_KEY_CONTENT": key.pemRepresentation,
        ]
        let first = try await Authorization(aliases).credentials()
        let second = try await Authorization(primary).credentials()
        let match = first.identity == second.identity
        #expect(match)
        let parts = first.token.components(separatedBy: ".")
        try #require(parts.count == 3)
        let encoded = parts[2].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let raw = Data(base64Encoded: encoded + "==") else {
            Issue.record("Missing signature")
            return
        }
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: raw)
        let valid = key.publicKey.isValidSignature(signature, for: Data(parts.prefix(2).joined(separator: ".").utf8))
        #expect(valid)
        let missing = Authorization([:])
        await #expect(throws: ServerError.self) { try await missing.credentials() }
    }

    /// Reject unsafe or ambiguous next links before any request can leave the trusted origin.
    @Test(arguments: [
        "https://example.invalid/v1/apps", "http://api.appstoreconnect.apple.com/v1/apps",
        "https://api.appstoreconnect.apple.com:444/v1/apps", "https://user@api.appstoreconnect.apple.com/v1/apps",
        "/v1/apps",
    ]) func pagination(_ next: String) async throws {
        let fixture = try Fixture()
        let count = Mutex(0)
        let api = ASCClient(fixture.environment) { _, _ in
            count.withLock { $0 += 1 }
            let body: Payload = ["data": [], "links": ["next": Payload(next)]]
            return (HTTPResponse(status: .ok), try body.encoded())
        }
        await #expect(throws: ServerError.self) { try await api.list("/v1/apps") }
        #expect(count.withLock { $0 } == 1)
    }

    /// Bounded safe reads retry 429, validate all pages and reject duplicate IDs.
    @Test(arguments: [true, false]) func pageRetry(_ duplicate: Bool) async throws {
        let fixture = try Fixture()
        let count = Mutex(0)
        let client = ASCClient(fixture.environment) { request, _ in
            let current = count.withLock {
                $0 += 1
                return $0
            }
            if current == 1 {
                return (HTTPResponse(status: .tooManyRequests, headerFields: [.retryAfter: "0"]), Data())
            }
            let page2 = request.url?.query == "cursor=2"
            var response: Payload = ["data": [["id": page2 && !duplicate ? "2" : "1", "type": "apps"]]]
            if !page2 { response["links"] = ["next": "https://api.appstoreconnect.apple.com/v1/apps?cursor=2"] }
            return (HTTPResponse(status: .ok), try response.encoded())
        }
        if duplicate {
            await #expect(throws: ServerError.self) { try await client.many("/v1/apps", "apps") }
        } else {
            let result = try await client.many("/v1/apps", "apps")
            #expect(result.map(\.id) == ["1", "2"])
        }
        #expect(count.withLock { $0 } == 3)
    }

    /// Provider diagnostics can carry private values. Expose only recognized codes and field names.
    @Test(arguments: [403, 409, 429, 500, 503]) func writeOnce(_ status: Int) async throws {
        let fixture = try Fixture()
        let count = Mutex(0)
        let client = ASCClient(fixture.environment) { _, _ in
            count.withLock { $0 += 1 }
            let response: Payload = [
                "errors": [
                    [
                        "detail": "PRIVATE", "code": "ENTITY_ERROR.ATTRIBUTE.INVALID",
                        "source": ["pointer": "/data/attributes/name"],
                    ], ["detail": "PRIVATE", "code": "PRIVATE", "source": ["pointer": "/data/attributes/PRIVATE"]],
                ]
            ]
            return (HTTPResponse(status: .init(code: status)), try response.encoded())
        }
        do {
            try await client.request("/v1/apps", .post, [:])
            Issue.record("Expected rejection")
        } catch let failure as ServerError {
            #expect(failure.disposition == (status >= 500 ? "outcomeUnknown" : "rejected"))
            #expect(try !failure.payload.serialized().contains("PRIVATE"))
            #expect(failure.details["validationErrors"].array.first?["field"] == "name")
        }
        #expect(count.withLock { $0 } == 1)
    }

    /// Interruption during an in-flight write cannot be classified as safe to repeat.
    @Test func cancellation() async throws {
        let fixture = try Fixture()
        let result = Task {
            let client = ASCClient(fixture.environment) { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
                return (HTTPResponse(status: .noContent), Data())
            }
            return try await client.request("/v1/apps", .post, [:])
        }
        do {
            _ = try await result.value
            Issue.record("Expected cancellation")
        } catch let failure as ServerError {
            #expect(failure.disposition == "outcomeUnknown" && failure.code == "cancelled")
        }
    }

    /// Only a fixed vocabulary crosses the logging boundary.
    @Test func diagnostics() {
        for outcome in Diagnostics.allCases {
            #expect(outcome.message == "🏪 operation | outcome=" + outcome.rawValue)
            #expect(outcome.failure == [Diagnostics.uncertain, .failed].contains(outcome))
        }
    }
}
