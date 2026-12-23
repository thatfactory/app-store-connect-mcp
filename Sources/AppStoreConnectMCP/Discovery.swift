import Foundation

/// Exact App Store identity and bounded public projections.
extension ASCClient {
    static let appFields = ["name", "bundleId", "sku", "primaryLocale"]
    static let versionFields = [
        "platform", "versionString", "appVersionState", "appStoreState", "copyright", "releaseType",
        "earliestReleaseDate",
    ]
    static let infoFields = ["locale", "name", "subtitle", "privacyPolicyUrl"]
    static let textFields = [
        "locale", "description", "keywords", "supportUrl", "marketingUrl", "promotionalText", "whatsNew",
    ]
    static let reviewFields =
        [
            "contactFirstName", "contactLastName", "contactPhone", "contactEmail", "demoAccountName",
            "demoAccountPassword",
        ] + ["demoAccountRequired", "notes"]
    static let editableInfo = Set(["PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED"])
    static let editableVersion = editableInfo.union(["METADATA_REJECTED"])
    static let knownInfo = editableInfo.union([
        "ACCEPTED", "IN_REVIEW", "PENDING_RELEASE", "READY_FOR_DISTRIBUTION", "READY_FOR_REVIEW",
        "REPLACED_WITH_NEW_INFO", "WAITING_FOR_REVIEW",
    ])
    /// Escape entire query values, including brackets and delimiters.
    static func query(_ fields: [(String, String)]) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return "?"
            + fields.map {
                ($0.0.addingPercentEncoding(withAllowedCharacters: allowed) ?? "") + "="
                    + ($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
            }.joined(separator: "&")
    }
    /// Filter by exact bundle ID, never by display name.
    func apps(_ args: Payload) async throws -> [Payload] {
        var fields = [("fields[apps]", Self.appFields.joined(separator: ","))]
        if args.has("bundleId") { fields.append(("filter[bundleId]", args["bundleId"].text)) }
        return try await many("/v1/apps" + Self.query(fields), "apps", Self.appFields).filter {
            !args.has("bundleId") || $0.attributes["bundleId"] == args["bundleId"]
        }
    }
    /// Require an exact numeric ID and matching bundle in the authenticated account.
    func verifiedApp(_ target: Payload) async throws -> Payload {
        let identifier = target["appStoreId"].text
        guard identifier.matches("^[0-9]+$") else {
            throw ServerError("appSelectionRequired", "Supply an existing appStoreId.")
        }
        let item = try await one("/v1/apps/" + identifier, "apps", Self.appFields)
        guard item.id == identifier, item.attributes["bundleId"] == target["bundleId"] else {
            throw ServerError(
                "identityMismatch", "App Store ID and bundle ID do not agree in the authenticated account.")
        }
        return item
    }
    /// Prepare manual bootstrap data only for an absent app.
    func prepare(_ args: Payload) async throws -> Payload {
        if args.has("appStoreId") { return ["status": "existing", "app": try await verifiedApp(args)] }
        let matches = try await apps(args)
        guard matches.count <= 1 else { throw ServerError("ambiguousApp", "Bundle discovery returned multiple apps.") }
        if let app = matches.first { return ["status": "existing", "app": app] }
        return [
            "status": "manualActionRequired",
            "reason":
                "Initial app creation requires the App Store Connect website; bundle registration does not create an app.",
            "bootstrap": args,
            "missing": Payload(["name", "sku", "primaryLocale", "platform"].filter { !args.has($0) }),
        ]
    }
    /// Observe a version without conflating its editability with the independent AppInfo state.
    func state(_ target: Payload) async throws -> Payload {
        let app = try await verifiedApp(target)
        let versions = try await many("/v1/apps/\(app.id)/appStoreVersions", "appStoreVersions", Self.versionFields)
        let infos = try await many("/v1/apps/\(app.id)/appInfos", "appInfos", ["state", "appStoreState"])
        var result: Payload = [
            "app": app, "credentialContext": Payload(try await authorization.credentials().identity),
            "versions": .array(versions), "appInfos": .array(infos), "appInfoLocalizations": [],
            "versionLocalizations": [], "screenshotSets": [:], "selectionRequired": Payload(!target.has("version")),
            "editable": false, "unavailable": [],
        ]
        if target.has("version") {
            let matches = versions.filter {
                $0.attributes["platform"] == target["platform"] && $0.attributes["versionString"] == target["version"]
            }
            guard matches.count == 1, let version = matches.first else {
                throw ServerError(
                    matches.isEmpty ? "versionNotFound" : "ambiguousVersion",
                    "Select an existing unique platform/version explicitly.")
            }
            result["version"] = version
            let editable = Self.editableVersion.contains(version.state)
            let candidates = infos.filter {
                Self.knownInfo.contains($0.state)
                    && (editable ? Self.editableInfo.contains($0.state) : $0.state == version.state)
            }
            guard candidates.count <= 1 else {
                throw ServerError(
                    "ambiguousAppInfo", "Multiple applicable app-information records require explicit resolution.")
            }
            var unavailable: [String] = []
            if let info = candidates.first {
                result["appInfo"] = info
                result["editable"] = Payload(editable && Self.editableInfo.contains(info.state))
                result["appInfoLocalizations"] = .array(
                    try await many(
                        "/v1/appInfos/\(info.id)/appInfoLocalizations", "appInfoLocalizations", Self.infoFields))
            } else {
                unavailable.append("No unique app-information record compatible with the selected version state.")
            }
            let locales = try await many(
                "/v1/appStoreVersions/\(version.id)/appStoreVersionLocalizations", "appStoreVersionLocalizations",
                Self.textFields)
            guard locales.count <= 100 else {
                throw ServerError("incompleteSnapshot", "Locale inventory exceeds the bounded snapshot size.")
            }
            result["versionLocalizations"] = .array(locales)
            for locale in locales { result["screenshotSets"][locale.id] = try await screenshotInventory(locale.id) }
            let raw = try await optional("/v1/appStoreVersions/\(version.id)/appStoreReviewDetail")
            if raw != .null {
                let review = try Self.resource(raw, "appStoreReviewDetails", Self.reviewFields)
                let present = Self.reviewFields.filter { review.attributes[$0] != .null && review.attributes[$0] != "" }
                var summary: Payload = [
                    "id": review["id"], "valueFingerprint": Payload(try Self.fingerprint(review.attributes)),
                    "presentFields": Payload(present),
                ]
                if review.attributes["demoAccountRequired"].isBool {
                    summary["demoAccountRequired"] = review.attributes["demoAccountRequired"]
                }
                result["review"] = summary
            } else {
                unavailable.append("Review details absent.")
            }
            result["unavailable"] = Payload(unavailable)
        }
        result["fingerprint"] = try Payload(result.encoded().sha256)
        return result
    }
    /// Drop CDN URLs and raw upload descriptors from every inventory.
    func screenshotInventory(_ localization: String) async throws -> Payload {
        let sets = try await many(
            "/v1/appStoreVersionLocalizations/\(localization)/appScreenshotSets", "appScreenshotSets",
            ["screenshotDisplayType"])
        guard sets.count <= 20 else {
            throw ServerError("incompleteSnapshot", "Display inventory exceeds the bounded snapshot size.")
        }
        var inventory: [Payload] = []
        for item in sets {
            let raw = try await list("/v1/appScreenshotSets/\(item.id)/appScreenshots")
            guard raw.count <= 10 else {
                throw ServerError("incompleteSnapshot", "Screenshot inventory exceeds the supported set limit.")
            }
            let images = try raw.map { value in
                var image = try Self.resource(value, "appScreenshots", ["fileName", "fileSize", "sourceFileChecksum"])
                if let state = value.attributes["assetDeliveryState"]["state"].string {
                    image["attributes"]["processingState"] = Payload(state)
                }
                return image
            }
            guard Set(images.map(\.id)).count == images.count else {
                throw ServerError("incompleteSnapshot", "Repeated screenshot identity.")
            }
            inventory.append(["resource": item, "screenshots": .array(images)])
        }
        return .array(inventory)
    }
}
