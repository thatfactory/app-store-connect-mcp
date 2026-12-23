import CryptoKit
import Foundation

/// Lazily load credentials so that offline validation never needs API keys.
actor Authorization {
    let environment: [String: String]
    let now: @Sendable () -> Date
    private var cached: (issued: Int, token: String, identity: String)?
    init(_ environment: [String: String], now: @escaping @Sendable () -> Date = { Date() }) {
        self.environment = environment
        self.now = now
    }
    /// Issue a short-lived ES256 token, also invalidating the cache on clock rollback.
    func credentials() throws -> (issued: Int, token: String, identity: String) {
        let issued = Int(now().timeIntervalSince1970)
        if let cached, issued >= cached.issued, issued < cached.issued + 1140 { return cached }
        func value(_ key: String, _ alias: String) throws -> String {
            guard let value = (environment[key] ?? environment[alias])?.trimmed, !value.isEmpty else {
                throw ServerError("invalidCredentials", "Missing or empty \(key).")
            }
            return value
        }
        let identifier = try value("APPSTORE_CONNECT_API_KEY_ID", "APP_STORE_KEY_ID")
        let issuer = try value("APPSTORE_CONNECT_API_ISSUER_ID", "APP_STORE_ISSUER_ID")
        var content = try value("APPSTORE_CONNECT_API_KEY_CONTENT", "APP_STORE_PRIVATE_KEY")
        guard identifier.matches("^[A-Za-z0-9]{1,64}$"), issuer.matches("^[A-Za-z0-9-]{1,128}$") else {
            throw ServerError("invalidCredentials", "Invalid key or issuer identifier.")
        }
        if content.count >= 2, content.first == content.last, content.first == "\"" || content.first == "'" {
            content = String(content.dropFirst().dropLast())
        }
        content =
            content.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\r\n", with: "\n").trimmed
        guard let key = try? P256.Signing.PrivateKey(pemRepresentation: content) else {
            throw ServerError("invalidCredentials", "API key must be a valid unencrypted P-256 EC private key.")
        }
        let header: Payload = ["alg": "ES256", "kid": Payload(identifier), "typ": "JWT"]
        let payload: Payload = [
            "iss": Payload(issuer), "iat": Payload(issued), "exp": Payload(issued + 1200), "aud": "appstoreconnect-v1",
        ]
        let input = try header.encoded().base64URL + "." + payload.encoded().base64URL
        let token = try input + "." + key.signature(for: Data(input.utf8)).rawRepresentation.base64URL
        let identity = try Payload([identifier, issuer, key.derRepresentation.base64EncodedString()]).encoded().sha256
        cached = (issued, token, identity)
        return (issued, token, identity)
    }
}
