import Foundation
import HTTPTypes
import HTTPTypesFoundation

/// An ephemeral bounded URLSession that never follows redirects or persists cookies.
final class Transport: NSObject, URLSessionTaskDelegate {
    typealias Send = @Sendable (HTTPRequest, Data?) async throws -> (HTTPResponse, Data)
    /// A Foundation bridge is required to attach request bodies to streamed response tasks.
    static func send(_ request: HTTPRequest, _ body: Data?) async throws -> (HTTPResponse, Data) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 30
        configuration.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: configuration, delegate: Transport(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let stream: URLSession.AsyncBytes
        let response: HTTPResponse
        if let body {
            guard var native = URLRequest(httpRequest: request) else {
                throw ServerError("invalidRequest", "Unsupported HTTP request.")
            }
            native.httpBody = body
            let (bytes, raw) = try await session.bytes(for: native)
            guard let converted = (raw as? HTTPURLResponse)?.httpResponse else {
                throw ServerError("invalidResponse", "Expected HTTP response.", "outcomeUnknown")
            }
            stream = bytes
            response = converted
        } else {
            (stream, response) = try await session.bytes(for: request)
        }
        let success = response.status.kind == .successful
        let limit = success ? 4_194_304 : 65536
        var data = Data()
        for try await byte in stream {
            if data.count >= limit {
                if !success { return (response, Data()) }
                throw ServerError(
                    "responseTooLarge", "Apple response exceeded the local byte limit.",
                    request.method == .get ? "rejected" : "outcomeUnknown")
            }
            data.append(byte)
        }
        return (response, data)
    }
    /// Reject redirects before forwarding credentials, signed URLs or request bodies.
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) { completionHandler(nil) }
}
