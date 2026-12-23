import CryptoKit
import Darwin
import Foundation
import Security

/// Public signing material stays in memory and never enters process arguments.
enum SigningMaterial {
    static let invalid = ServerError("invalidCsr", "Supply one valid signed PKCS#10 request.")
    /// Reject partial or concatenated DER objects.
    static func envelope(_ data: Data) -> Bool {
        guard data.count >= 2, data[0] == 48 else { return false }
        let first = Int(data[1])
        if first < 128 { return first + 2 == data.count }
        let count = first & 127
        guard count > 0, count <= 4, count + 2 <= data.count, data[2] != 0 else { return false }
        let length = data[2..<(count + 2)].reduce(0) { $0 * 256 + Int($1) }
        return length >= 128 && length + count + 2 == data.count
    }
    /// Use the platform certificate parser and compare native public key representations.
    static func certificate(_ bytes: Data) throws -> String {
        guard envelope(bytes), let certificate = SecCertificateCreateWithData(nil, bytes as CFData),
            let key = SecCertificateCopyKey(certificate), let data = SecKeyCopyExternalRepresentation(key, nil) as Data?
        else { throw ServerError("invalidArtifact", "Downloaded certificate is not a valid DER X.509 certificate.") }
        return data.sha256
    }
    /// Verify the CSR signature with the existing macOS system tool before inspecting its public key.
    static func csr(_ bytes: Data) throws -> Payload {
        try Task.checkCancellation()
        guard bytes.count <= 65536, let decoded = String(data: bytes, encoding: .utf8) else { throw invalid }
        let text = decoded.replacingOccurrences(of: "\r\n", with: "\n").trimmed
        if text.contains("PRIVATE KEY") {
            throw ServerError(
                "privateKeyForbidden",
                "Supply only a public certificate signing request; private signing keys are never accepted.")
        }
        let parts = text.components(separatedBy: "\n")
        guard parts.count >= 3,
            ["-----BEGIN CERTIFICATE REQUEST-----", "-----BEGIN NEW CERTIFICATE REQUEST-----"].contains(parts[0]),
            parts.last == parts[0].replacingOccurrences(of: "BEGIN", with: "END")
        else { throw invalid }
        let base64 = parts.dropFirst().dropLast().joined()
        guard let der = Data(base64Encoded: base64), der.base64EncodedString() == base64, envelope(der) else {
            throw invalid
        }
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = ["req", "-inform", "DER", "-noout", "-verify", "-pubkey"]
        process.environment = [:]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let timeout = Task.detached {
            try await Task.sleep(for: .seconds(10))
            if process.isRunning { process.terminate() }
        }
        defer {
            timeout.cancel()
            if process.isRunning { process.terminate() }
        }
        try input.fileHandleForWriting.write(contentsOf: der)
        try input.fileHandleForWriting.close()
        var response = Data()
        while let next = try output.fileHandleForReading.read(upToCount: 8192), !next.isEmpty {
            response.append(next)
            guard response.count <= 65536 else { throw invalid }
        }
        process.waitUntilExit()
        try Task.checkCancellation()
        let lines = String(decoding: response, as: UTF8.self).components(separatedBy: "\n")
        guard process.terminationStatus == 0, lines.contains(where: { $0.lowercased().hasSuffix("verify ok") }),
            let first = lines.firstIndex(of: "-----BEGIN PUBLIC KEY-----"),
            let last = lines.firstIndex(of: "-----END PUBLIC KEY-----"), last > first,
            let key = Data(base64Encoded: lines[(first + 1)..<last].joined())
        else { throw invalid }
        var result: Payload = ["pem": Payload(text + "\n"), "sha256": Payload(der.sha256)]
        if let ec = try? P256.Signing.PublicKey(derRepresentation: key) {
            result = result.adding([
                "algorithm": "EC", "curve": "prime256v1", "fingerprint": Payload(ec.x963Representation.sha256),
            ])
        } else if let ec = try? P384.Signing.PublicKey(derRepresentation: key) {
            result = result.adding([
                "algorithm": "EC", "curve": "secp384r1", "fingerprint": Payload(ec.x963Representation.sha256),
            ])
        } else {
            let attributes =
                [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
            guard let rsa = SecKeyCreateWithData(key as CFData, attributes, nil),
                let raw = SecKeyCopyExternalRepresentation(rsa, nil) as Data?,
                let properties = SecKeyCopyAttributes(rsa) as? [String: Any],
                let bits = properties[kSecAttrKeySizeInBits as String] as? Int, (2048...8192).contains(bits)
            else { throw ServerError("unsupportedCsrKey", "Use RSA 2048–8192 bits or EC P-256 or P-384.") }
            result = result.adding(["algorithm": "RSA", "bits": Payload(bits), "fingerprint": Payload(raw.sha256)])
        }
        return result
    }
}
