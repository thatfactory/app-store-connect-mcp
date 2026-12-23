import CFNetwork
import Darwin
import Foundation
import HTTPTypes
import HTTPTypesFoundation
import Network
import Security

/// One bounded asset PUT. Bearer credentials never reach this transport.
struct StoragePart: Sendable {
    let offset: Int
    let length: Int
    let request: HTTPRequest
    let url: URL
    static let unsafe = ServerError("unsafeUploadDestination", "Require audited Apple storage with public DNS answers.")
    static let interrupted = ServerError(
        "uploadTransportFailed", "Storage transfer was interrupted; the reservation is retained.", "outcomeUnknown")
    /// Require a disjoint, total cover, preserving Apple's transfer order.
    static func parts(_ value: Payload, _ size: Int) throws -> [Self] {
        let invalid = ServerError("invalidUploadOperations", "Require complete, disjoint Apple upload ranges.")
        guard value.isArray, (1...100).contains(value.array.count) else { throw invalid }
        let parts = try value.array.map { item -> Self in
            guard item["method"] == "PUT", let offset = item["offset"].integer, let length = item["length"].integer,
                offset >= 0, length > 0, length <= size, offset <= size - length, item["requestHeaders"].isArray,
                item["requestHeaders"].array.count <= 32
            else { throw invalid }
            guard let url = URL(string: item["url"].text, encodingInvalidCharacters: false), url.scheme == "https",
                url.user == nil, url.password == nil, url.fragment == nil, url.port == nil,
                let host = url.host?.lowercased(),
                host.matches(#"^(?:[a-z0-9-]+\.)*(?:blobstore|object-storage)\.apple\.com$"#)
            else { throw ServerError("unsafeUploadUrl", "Require an audited Apple storage HTTPS URL.") }
            var request = HTTPRequest(method: .put, url: url)
            for header in item["requestHeaders"].array {
                let name = header["name"].text.lowercased()
                guard name.matches("^[-a-z0-9]+$"), let key = HTTPField.Name(name), let value = header["value"].string,
                    value.utf8.count <= 8192, !value.matches(#"[\x00-\x1f\x7f]"#), request.headerFields[key] == nil,
                    ![
                        "authorization", "proxy-authorization", "cookie", "host", "connection", "transfer-encoding",
                        "expect", "trailer", "upgrade",
                    ].contains(name), key != .contentLength || value == String(length)
                else {
                    throw ServerError("invalidUploadHeaders", "Storage headers are malformed, duplicated or unsafe.")
                }
                request.headerFields[key] = value
            }
            request.headerFields[.contentLength] = String(length)
            return Self(offset: offset, length: length, request: request, url: url)
        }
        var next = 0
        for part in parts.sorted(by: { $0.offset < $1.offset }) {
            guard part.offset == next else { throw invalid }
            next += part.length
        }
        guard next == size else { throw invalid }
        return parts
    }
    /// Exclude private, special-purpose, loopback and documentation ranges.
    static func isPublic(_ address: String) -> Bool {
        if let ipv4 = IPv4Address(address) {
            let bytes = Array(ipv4.rawValue)
            let first = bytes[0]
            let second = bytes[1]
            let third = bytes[2]
            if [0, 10, 127].contains(first) || first >= 224 { return false }
            if first == 169 && second == 254 || first == 172 && (16...31).contains(second)
                || first == 100 && (64...127).contains(second)
            {
                return false
            }
            if first == 192 && (second == 168 || second == 0 && [0, 2].contains(third) || second == 88 && third == 99) {
                return false
            }
            if first == 198 && ([18, 19].contains(second) || second == 51 && third == 100)
                || first == 203 && second == 0 && third == 113
            {
                return false
            }
            return true
        }
        guard !address.contains("."), let ipv6 = IPv6Address(address) else { return false }
        let bytes = Array(ipv6.rawValue)
        let first = Int(bytes[0]) * 256 + Int(bytes[1])
        let second = Int(bytes[2]) * 256 + Int(bytes[3])
        return (0x2000...0x3fff).contains(first) && !(first == 0x2001 && (second < 0x200 || second == 0xdb8))
            && first != 0x2002 && !(first == 0x3fff && second < 0x1000)
    }
    /// Pin one checked numeric destination while preserving TLS SNI and system trust.
    func transfer(_ data: Data) async throws {
        guard let host = url.host, data.count >= offset + length else { throw Self.unsafe }
        let address = try Self.resolve(host)
        try Task.checkCancellation()
        let options = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(options.securityProtocolOptions, host)
        sec_protocol_options_add_tls_application_protocol(options.securityProtocolOptions, "http/1.1")
        let connection = NWConnection(host: address, port: .https, using: NWParameters(tls: options))
        let message = CFHTTPMessageCreateRequest(
            nil, request.method.rawValue as CFString, url as CFURL, kCFHTTPVersion1_1
        ).takeRetainedValue()
        CFHTTPMessageSetHeaderFieldValue(message, "Host" as CFString, host as CFString)
        CFHTTPMessageSetHeaderFieldValue(message, "Connection" as CFString, "close" as CFString)
        for field in request.headerFields {
            CFHTTPMessageSetHeaderFieldValue(message, field.name.rawName as CFString, field.value as CFString)
        }
        guard let headers = CFHTTPMessageCopySerializedMessage(message)?.takeRetainedValue() as Data? else {
            throw Self.unsafe
        }
        let payload = headers + data[offset..<(offset + length)]
        let timer = Task.detached {
            try await Task.sleep(for: .seconds(30))
            connection.cancel()
        }
        defer {
            timer.cancel()
            connection.cancel()
        }
        try await withTaskCancellationHandler {
            connection.start(queue: .global(qos: .utility))
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                connection.send(
                    content: payload,
                    completion: .contentProcessed { error in
                        if error != nil {
                            continuation.resume(throwing: Self.interrupted)
                        } else {
                            continuation.resume()
                        }
                    })
            }
            let response = try await Self.readResponse(connection)
            if response.status.kind != .successful {
                let code =
                    response.status.kind == .redirection
                    ? "uploadRedirect"
                    : response.status == .forbidden
                        ? "uploadUrlExpired"
                        : response.status == .tooManyRequests ? "uploadRateLimited" : "uploadRejected"
                throw ServerError(
                    code, "Storage rejected this byte range.", "rejected",
                    details: ["status": Payload(response.status.code)])
            }
        } onCancel: {
            connection.cancel()
        }
    }
    /// Read only a bounded HTTP status response, without following a redirect.
    private static func readResponse(_ connection: NWConnection) async throws -> HTTPResponse {
        var buffer = Data()
        while buffer.count < 65536 {
            let bytes: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, error in
                    guard error == nil, let data, !data.isEmpty else {
                        continuation.resume(throwing: interrupted)
                        return
                    }
                    continuation.resume(returning: data)
                }
            }
            buffer.append(bytes)
            if let end = buffer.range(of: Data("\r\n\r\n".utf8))?.upperBound {
                let message = CFHTTPMessageCreateEmpty(nil, false).takeRetainedValue()
                guard
                    buffer.withUnsafeBytes({
                        CFHTTPMessageAppendBytes(message, $0.bindMemory(to: UInt8.self).baseAddress!, end)
                    }), CFHTTPMessageIsHeaderComplete(message)
                else { throw interrupted }
                let code = CFHTTPMessageGetResponseStatusCode(message)
                guard (100...599).contains(code) else { throw interrupted }
                return HTTPResponse(status: .init(code: code))
            }
        }
        throw interrupted
    }
    /// Validate every DNS answer before choosing a numeric endpoint.
    private static func resolve(_ host: String) throws -> NWEndpoint.Host {
        var hints = addrinfo()
        var answers: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(host, nil, &hints, &answers) == 0, let first = answers else { throw unsafe }
        defer { freeaddrinfo(first) }
        var item = answers
        var selected: NWEndpoint.Host?
        var count = 0
        while let current = item?.pointee {
            try Task.checkCancellation()
            var bytes = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            count += 1
            guard count <= 16,
                getnameinfo(current.ai_addr, current.ai_addrlen, &bytes, socklen_t(bytes.count), nil, 0, NI_NUMERICHOST)
                    == 0
            else { throw unsafe }
            let address = String(
                decoding: bytes.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard isPublic(address) else { throw unsafe }
            if selected == nil { selected = NWEndpoint.Host(address) }
            item = current.ai_next
        }
        guard let selected else { throw unsafe }
        return selected
    }
}
