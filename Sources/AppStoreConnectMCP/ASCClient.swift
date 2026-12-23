import CryptoKit
import Foundation
import HTTPTypes
import HTTPTypesFoundation

/// The only authorized App Store Connect HTTP boundary. Writes are never retried.
struct ASCClient: Sendable {
    let authorization: Authorization
    let send: Transport.Send
    static let origin = "https://api.appstoreconnect.apple.com"
    static let fingerprintKey = SymmetricKey(size: .bits256)
    init(_ environment: [String: String], send: @escaping Transport.Send = Transport.send) {
        authorization = Authorization(environment)
        self.send = send
    }
    /// Bind sensitive fields without disclosing their value to callers.
    static func fingerprint(_ value: Payload) throws -> String {
        try Data(HMAC<SHA256>.authenticationCode(for: value.encoded(), using: fingerprintKey)).hex
    }
    /// Check original and pagination destinations before attaching bearer credentials.
    static func url(_ path: String) throws -> URL {
        let candidate = path.hasPrefix("/") ? origin + path : path
        guard let url = URL(string: candidate), url.scheme == "https", url.host == "api.appstoreconnect.apple.com",
            url.port == nil, url.user == nil, url.password == nil, url.fragment == nil,
            url.path.matches("^/v[1-9][0-9]*/")
        else { throw ServerError("unsafeUrl", "Only the exact public Apple API origin is allowed.") }
        return url
    }
    /// Execute one credentialed request, with bounded retries only for safe reads.
    @discardableResult func request(_ path: String, _ method: HTTPRequest.Method = .get, _ body: Payload? = nil)
        async throws -> Payload
    {
        let url = try Self.url(path)
        try Task.checkCancellation()
        var request = HTTPRequest(method: method, url: url)
        request.headerFields[.authorization] = try await "Bearer " + authorization.credentials().token
        request.headerFields[.accept] = "application/json"
        if body != nil { request.headerFields[.contentType] = "application/json" }
        let bytes = try body?.encoded()
        var details: Payload = ["requestId": Payload(UUID().uuidString.lowercased())]
        let write = method != .get
        for attempt in 0...2 {
            try Task.checkCancellation()
            let response: HTTPResponse
            let data: Data
            do { (response, data) = try await send(request, bytes) } catch let error as ServerError {
                throw error
            } catch {
                let cancelled = Task.isCancelled || (error as? URLError)?.code == .timedOut
                throw ServerError(
                    cancelled ? "cancelled" : "transportFailed",
                    cancelled ? "Apple request cancelled or timed out." : "Apple transport failed.",
                    write ? "outcomeUnknown" : "notStarted", details: details)
            }
            let status = response.status
            details["status"] = Payload(status.code)
            if status.kind != .successful {
                if !write && attempt < 2 && (status == .tooManyRequests || status.kind == .serverError) {
                    var seconds = attempt == 0 ? 0.1 : 0.2
                    if let retry = response.headerFields[.retryAfter] {
                        let format = DateFormatter()
                        format.locale = Locale(identifier: "en_US_POSIX")
                        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                        guard let delay = Double(retry) ?? format.date(from: retry)?.timeIntervalSinceNow,
                            (0...2).contains(delay)
                        else {
                            throw ServerError(
                                "rateLimited", "Retry guidance exceeds the local retry budget.", "rejected",
                                details: details)
                        }
                        seconds = delay
                    }
                    try await Task.sleep(for: .seconds(seconds))
                    continue
                }
                let code: [HTTPResponse.Status: String] = [
                    .unauthorized: "authenticationFailed", .forbidden: "permissionDenied", .conflict: "conflict",
                    .tooManyRequests: "rateLimited",
                ]
                let errors = Self.validationErrors(data)
                if !errors.isEmpty { details["validationErrors"] = .array(errors) }
                throw ServerError(
                    code[status] ?? "appleApiError", "Apple API returned HTTP \(status.code).",
                    write && status.kind == .serverError ? "outcomeUnknown" : "rejected", details: details)
            }
            if status == .noContent { return .null }
            guard data.count <= 4_194_304, let value = try? Payload.parse(data) else {
                throw ServerError(
                    data.count > 4_194_304 ? "responseTooLarge" : "invalidResponse",
                    "Apple returned an invalid or oversized JSON response.", write ? "outcomeUnknown" : "rejected",
                    details: details)
            }
            return value
        }
        throw ServerError("rateLimited", "Read retry budget exceeded.")
    }
    /// Handle only an explicitly absent resource as missing.
    func optional(_ path: String) async throws -> Payload {
        do { return try await request(path)["data"] } catch let error as ServerError
            where error.details["status"] == 404
        { return .null }
    }
    /// Validate every page and reject partial, repeated or oversized observations.
    func list(_ path: String) async throws -> [Payload] {
        var next = path
        var visited = Set<String>()
        var items: [Payload] = []
        var remaining = 64 * 1024 * 1024
        while !next.isEmpty {
            let url = try Self.url(next).absoluteString
            guard visited.count < 100, visited.insert(url).inserted else {
                throw ServerError("incompleteSnapshot", "Pagination loop or page limit reached.")
            }
            let document = try await request(url)
            let links = document["links"]
            guard document["data"].isArray, !document.has("links") || links.isObject,
                links["next"] == .null || links["next"].string != nil
            else { throw ServerError("invalidResponse", "Expected a paginated JSON:API collection.") }
            remaining -= try document.encoded().count
            items += document["data"].array
            guard items.count <= 10000, remaining >= 0 else {
                throw ServerError("incompleteSnapshot", "Collection exceeds the local item limit.")
            }
            next = links["next"].text
        }
        return items
    }
    /// Validate JSON:API identities before using them to build a URL.
    static func resource(_ raw: Payload, _ type: String, _ fields: [String] = []) throws -> Payload {
        guard raw["type"].text == type, raw["id"].text.matches("^[A-Za-z0-9_-]{1,128}$"),
            !raw.has("attributes") || raw["attributes"].isObject
        else { throw ServerError("invalidResponse", "Apple resource type or identity is invalid.") }
        let attributes = raw["attributes"].only(fields)
        guard attributes.object.values.allSatisfy({ !$0.isObject && !$0.isArray }) else {
            throw ServerError("invalidResponse", "Apple attribute has an unexpected type.")
        }
        return ["type": Payload(type), "id": raw["id"], "attributes": attributes]
    }
    /// Read one resource and project its public fields.
    func one(_ path: String, _ type: String, _ fields: [String] = []) async throws -> Payload {
        try await Self.resource(request(path)["data"], type, fields)
    }
    /// Reject duplicate resource identities across pages.
    func many(_ path: String, _ type: String, _ fields: [String] = []) async throws -> [Payload] {
        let result = try await list(path).map { try Self.resource($0, type, fields) }
        guard Set(result.map { $0.id }).count == result.count else {
            throw ServerError("incompleteSnapshot", "Duplicate resource IDs in paginated snapshot.")
        }
        return result
    }
    /// Keep only known field names and allowlisted error codes.
    static func validationErrors(_ data: Data) -> [Payload] {
        guard data.count <= 65536, let value = try? Payload.parse(data) else { return [] }
        let codes = Set(
            "ENTITY_ERROR.ATTRIBUTE.INVALID ENTITY_ERROR.ATTRIBUTE.REQUIRED ENTITY_ERROR.ATTRIBUTE.INVALID.DUPLICATE ENTITY_ERROR.RELATIONSHIP.INVALID ENTITY_ERROR.RELATIONSHIP.REQUIRED PARAMETER_ERROR.INVALID PARAMETER_ERROR.MISSING STATE_ERROR FORBIDDEN_ERROR NOT_FOUND UNEXPECTED_ERROR"
                .components(separatedBy: " "))
        let fields = Set(
            "name subtitle privacyPolicyUrl description keywords supportUrl marketingUrl promotionalText whatsNew copyright releaseType versionString platform locale contactFirstName contactLastName contactPhone contactEmail demoAccountName demoAccountPassword demoAccountRequired notes primaryCategory secondaryCategory app appInfo appStoreVersion bundleId identifier capabilityType settings certificateType csrContent activated udid status profileType certificates devices"
                .components(separatedBy: " "))
        return value["errors"].array.prefix(20).compactMap { issue in
            guard issue.isObject else { return nil }
            var result: Payload = [
                "code": codes.contains(issue["code"].text) ? issue["code"] : "UNCLASSIFIED_APPLE_ERROR"
            ]
            let pointer = issue["source"]["pointer"].text
            if pointer.matches(#"^/data/(?:attributes|relationships)/[A-Za-z]+(?:/(?:data|id|type|[0-9]{1,3}))*$"#) {
                let field = pointer.components(separatedBy: "/")[3]
                if fields.contains(field) { result["field"] = Payload(field) }
            }
            return result
        }
    }
}

extension JSONValue {
    var id: String { self["id"].text }
    var attributes: Self { self["attributes"] }
    var state: String {
        attributes["state"].string ?? attributes["appVersionState"].string ?? attributes["appStoreState"].string
            ?? "UNKNOWN"
    }
    /// Read an exact typed parent relationship, rejecting missing IDs.
    func relation(_ name: String, _ type: String) throws -> String {
        try ASCClient.resource(self["relationships"][name]["data"], type).id
    }
    /// Construct a JSON:API to-one linkage.
    static func link(_ type: String, _ identifier: String) -> Self {
        ["data": ["type": Payload(type), "id": Payload(identifier)]]
    }
}
