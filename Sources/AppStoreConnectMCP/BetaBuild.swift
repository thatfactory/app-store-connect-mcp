import Foundation

/// Separate build membership, external distribution, encryption and beta review evidence.
struct BetaBuild: Sendable {
    let identity: Payload
    let detail: Payload
    let external: Payload
    let review: Payload
    let member: Payload
    var identifier: String { identity.id }
    var prefix: String { "build:" + identifier + ":" }
    var fields: Payload {
        [
            prefix + "identity": identity, prefix + "detail": detail, prefix + "external": external,
            prefix + "review": review, prefix + "membership": member,
        ]
    }
    var blockers: [String] {
        var reasons: [String] = []
        if identity["processingState"] != "VALID" { reasons.append("buildNotValid") }
        if identity["audience"] != "APP_STORE_ELIGIBLE" { reasons.append("internalOnlyBuild") }
        if identity["expired"].enabled || external == "EXPIRED" { reasons.append("buildExpired") }
        let encryption = identity["usesNonExemptEncryption"]
        if encryption == .null || encryption.enabled && identity["encryptionDeclarationState"] != "APPROVED"
            || ["MISSING_EXPORT_COMPLIANCE", "IN_EXPORT_COMPLIANCE_REVIEW"].contains(external.text)
        {
            reasons.append("exportComplianceUnresolved")
        }
        if ![
            "READY_FOR_BETA_SUBMISSION", "WAITING_FOR_BETA_REVIEW", "IN_BETA_REVIEW", "BETA_APPROVED",
            "READY_FOR_BETA_TESTING", "IN_BETA_TESTING",
        ].contains(external.text) {
            reasons.append("externalStateBlocksDistribution")
        }
        if review["state"] == "REJECTED" { reasons.append("betaReviewRejected") }
        return reasons
    }
    var observation: Payload {
        var reasons = blockers
        if member == false { reasons.append("buildNotInSelectedGroup") }
        let waiting =
            ["WAITING_FOR_BETA_REVIEW", "IN_BETA_REVIEW"].contains(external.text)
            || ["WAITING_FOR_REVIEW", "IN_REVIEW"].contains(review["state"].text)
        if waiting { reasons.append("waitingForBetaReview") }
        if external == "READY_FOR_BETA_SUBMISSION" && review == .null { reasons.append("betaReviewSubmissionRequired") }
        if external == "BETA_APPROVED" || external == "READY_FOR_BETA_TESTING" {
            reasons.append("externalTestingNotActive")
        }
        return identity.adding([
            "externalState": external, "review": review, "inSelectedGroup": member,
            "autoNotifyEnabled": detail["autoNotifyEnabled"], "waitingForReview": Payload(waiting),
            "readyForTesters": Payload(member.enabled && external == "IN_BETA_TESTING" && reasons.isEmpty),
            "blockers": Payload(reasons),
        ])
    }
    /// Recheck eligibility immediately before a dependent attachment.
    func eligible(_ remote: Payload) throws {
        let build = Self(
            identity: remote[prefix + "identity"], detail: remote[prefix + "detail"],
            external: remote[prefix + "external"], review: remote[prefix + "review"],
            member: remote[prefix + "membership"])
        guard build.blockers.isEmpty else {
            throw ServerError(
                "betaBuildBlocked",
                "Build " + identifier + " is blocked: " + build.blockers.joined(separator: ", ") + ".")
        }
    }
}

extension ASCClient {
    /// Cross-check all parent relationships and refuse unknown provider state.
    func betaBuild(_ app: Payload, _ item: Payload, _ member: Payload) async throws -> BetaBuild {
        let identifier = item["buildId"].text
        let platform = item["platform"]
        let wrong = ServerError(
            "wrongBuildPlatform", "The exact build must have the selected platform declared in app.json.")
        guard app["platforms"].array.contains(platform) else { throw wrong }
        let fields = [
            "version", "processingState", "buildAudienceType", "expired", "expirationDate", "usesNonExemptEncryption",
        ]
        let path = "/v1/builds/" + identifier
        let query = Self.query([
            ("include", "app,preReleaseVersion,appEncryptionDeclaration"),
            (
                "fields[builds]",
                (fields + ["app", "preReleaseVersion", "appEncryptionDeclaration"]).joined(separator: ",")
            ), ("fields[preReleaseVersions]", "version,platform"), ("fields[apps]", "bundleId"),
            ("fields[appEncryptionDeclarations]", "appEncryptionDeclarationState"),
        ])
        let document = try await request(path + query)
        let raw = document["data"]
        let build = try Self.resource(raw, "builds", fields)
        let invalid = ServerError(
            "incompleteSnapshot", "TestFlight build linkage or state is missing, ambiguous or unknown.")
        guard build.id == identifier, try raw.relation("app", "apps") == app["app"]["appStoreId"].text else {
            throw ServerError("wrongBuild", "The exact build must belong to the verified app.")
        }
        func included(_ name: String, _ type: String, _ fields: [String]) throws -> Payload {
            let identifier = try raw.relation(name, type)
            let matches = document["included"].array.filter { $0.id == identifier && $0["type"].text == type }
            guard matches.count == 1, let item = matches.first else { throw invalid }
            return try Self.resource(item, type, fields).attributes
        }
        let version = try included("preReleaseVersion", "preReleaseVersions", ["platform", "version"])
        guard version["platform"] == platform else { throw wrong }
        let values = build.attributes
        guard !values["version"].text.trimmed.isEmpty, !version["version"].text.trimmed.isEmpty,
            values["expired"].isBool,
            values["usesNonExemptEncryption"] == .null || values["usesNonExemptEncryption"].isBool,
            ["PROCESSING", "FAILED", "INVALID", "VALID"].contains(values["processingState"].text),
            ["APP_STORE_ELIGIBLE", "INTERNAL_ONLY"].contains(values["buildAudienceType"].text)
        else { throw invalid }
        var expired = values["expired"].enabled
        if values["expirationDate"] != .null {
            let text = values["expirationDate"].text
            guard
                let expiration = (try? Date(text, strategy: .iso8601))
                    ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            else { throw invalid }
            expired = expired || expiration <= Date()
        }
        var encryption: Payload = .null
        if raw["relationships"]["appEncryptionDeclaration"]["data"] != .null {
            encryption = try included(
                "appEncryptionDeclaration", "appEncryptionDeclarations", ["appEncryptionDeclarationState"])[
                    "appEncryptionDeclarationState"]
            guard ["CREATED", "IN_REVIEW", "APPROVED", "REJECTED", "INVALID", "EXPIRED"].contains(encryption.text)
            else { throw invalid }
        }
        let identity: Payload = [
            "id": Payload(identifier), "appId": app["app"]["appStoreId"], "platform": platform,
            "version": version["version"], "buildNumber": values["version"],
            "processingState": values["processingState"], "audience": values["buildAudienceType"],
            "expired": Payload(expired), "expirationDate": values["expirationDate"],
            "usesNonExemptEncryption": values["usesNonExemptEncryption"], "encryptionDeclarationState": encryption,
        ]
        let detail = try await one(
            path + "/buildBetaDetail", "buildBetaDetails", ["autoNotifyEnabled", "externalBuildState"])
        let external = detail.attributes["externalBuildState"]
        let notify = detail.attributes["autoNotifyEnabled"]
        guard
            [
                "PROCESSING", "PROCESSING_EXCEPTION", "MISSING_EXPORT_COMPLIANCE", "READY_FOR_BETA_TESTING",
                "IN_BETA_TESTING", "EXPIRED", "READY_FOR_BETA_SUBMISSION", "IN_EXPORT_COMPLIANCE_REVIEW",
                "WAITING_FOR_BETA_REVIEW", "IN_BETA_REVIEW", "BETA_REJECTED", "BETA_APPROVED", "NOT_APPLICABLE",
            ].contains(external.text), notify == .null || notify.isBool
        else { throw invalid }
        let reviewPath =
            "/v1/betaAppReviewSubmissions"
            + Self.query([
                ("filter[build]", identifier), ("include", "build"),
                ("fields[betaAppReviewSubmissions]", "betaReviewState,build"), ("fields[builds]", "version"),
            ])
        let entries = try await list(reviewPath)
        var review: Payload = .null
        if let entry = entries.first {
            let value = try Self.resource(entry, "betaAppReviewSubmissions", ["betaReviewState"])
            guard entries.count == 1, try entry.relation("build", "builds") == identifier,
                ["WAITING_FOR_REVIEW", "IN_REVIEW", "REJECTED", "APPROVED"].contains(
                    value.attributes["betaReviewState"].text)
            else { throw invalid }
            review = ["id": value["id"], "state": value.attributes["betaReviewState"]]
        }
        return BetaBuild(
            identity: identity, detail: ["id": detail["id"], "autoNotifyEnabled": notify], external: external,
            review: review, member: member)
    }
}
