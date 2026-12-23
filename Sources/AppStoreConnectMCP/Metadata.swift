import Foundation
import HTTPTypes

extension Repository {
    /// Assemble only explicitly selected metadata, inheriting defaults only for omitted values.
    func metadataIntent(_ categories: Bool) -> Payload {
        var intent: Payload = [:]
        let manifest = desired[prefix + "/version.json"]
        if domains.contains("version") {
            intent["version"] = manifest.only(["platform", "versionString", "copyright", "releaseType"])
        }
        for locale in locales {
            if domains.contains("appInfo") {
                var values = desired["info/\(locale).json"].only(["name", "subtitle", "privacyPolicyUrl"])
                if !values.has("privacyPolicyUrl"), app["defaults"].has("privacyPolicyUrl") {
                    values["privacyPolicyUrl"] = app["defaults"]["privacyPolicyUrl"]
                }
                if !values.object.isEmpty { intent["info:" + locale] = values.adding(["locale": Payload(locale)]) }
            }
            if domains.contains("versionMetadata") {
                let path = prefix + "/localizations/" + locale + "/"
                var values = desired[path + "metadata.json"].only(["supportUrl", "marketingUrl"])
                if !values.has("supportUrl"), manifest["defaults"].has("supportUrl") {
                    values["supportUrl"] = manifest["defaults"]["supportUrl"]
                }
                for (field, file) in Repository.textFiles where desired.has(path + file) {
                    values[field] = desired[path + file]
                }
                if !values.object.isEmpty { intent["text:" + locale] = values.adding(["locale": Payload(locale)]) }
            }
        }
        if domains.contains("review") {
            var values = resolved(desired[prefix + "/review.json"])
            if desired.has(prefix + "/review-notes.txt") { values["notes"] = desired[prefix + "/review-notes.txt"] }
            if !values.object.isEmpty { intent["review"] = values }
        }
        if categories && app.has("categories") {
            intent["categories"] = ["primaryCategory": app["categories"]["primary"]]
            if app["categories"].has("secondary") {
                intent["categories"]["secondaryCategory"] = app["categories"]["secondary"]
            }
        }
        return intent
    }
}

extension Service {
    /// Capture exact version, independent AppInfo state and managed metadata siblings.
    func metadata(_ args: Payload, _ proposing: Bool) async throws -> Snapshot {
        let domains = args["domains"].strings
        let locales = args["locales"].strings
        let manage = args["manageCategories"].enabled
        guard Set(domains).count == domains.count, Set(locales).count == locales.count,
            !manage || domains.contains("appInfo")
        else {
            throw ServerError("invalidSelection", "Use unique domains/locales; category management requires appInfo.")
        }
        let local = try Repository(args, config: config, catalog: catalog)
        try local.requireValid()
        let intent = local.metadataIntent(manage)
        let app = try await api.verifiedApp(local.app["app"])
        let platform = Payload(Repository.platforms[args["platform"].text] ?? "")
        let versions = try await api.many(
            "/v1/apps/\(app.id)/appStoreVersions", "appStoreVersions", Array(ASCClient.versionFields.dropLast()))
        let matches = versions.filter {
            $0.attributes["platform"] == platform && $0.attributes["versionString"] == args["version"]
        }
        guard matches.count <= 1 else {
            throw ServerError("ambiguousVersion", "Multiple exact platform/version matches.")
        }
        let version = matches.first
        let released = ["READY_FOR_DISTRIBUTION", "READY_FOR_SALE", "REPLACED_WITH_NEW_VERSION"]
        if let version {
            guard ASCClient.editableVersion.contains(version.state) else {
                throw ServerError("noneditableVersion", "Selected version is not in a supported editable state.")
            }
        } else {
            guard domains.contains("version") else {
                throw ServerError(
                    "versionNotFound", "Version creation requires the explicitly selected shared version domain.")
            }
            guard !versions.contains(where: { $0.attributes["platform"] == platform && !released.contains($0.state) })
            else {
                throw ServerError(
                    "versionCreationBlocked", "Resolve the existing platform version before creating another.")
            }
            guard intent["version"].has("releaseType") else {
                throw ServerError("creationIncomplete", "New versions require an explicit releaseType in version.json.")
            }
        }
        if !versions.contains(where: {
            $0.attributes["platform"] == platform && $0.id != version?.id && released.contains($0.state)
        }), intent.object.contains(where: { $0.key.hasPrefix("text:") && $0.value.has("whatsNew") }) {
            throw ServerError(
                "initialReleaseNotes",
                "The initial release uses description text; omit whats-new.txt until an update to a released version.")
        }
        let infos = try await api.many("/v1/apps/\(app.id)/appInfos", "appInfos", ["state", "appStoreState"])
        guard infos.allSatisfy({ ASCClient.knownInfo.contains($0.state) }) else {
            throw ServerError("unknownAppInfoState", "App information contains an unknown state.")
        }
        let editable = infos.filter { ASCClient.editableInfo.contains($0.state) }
        guard editable.count <= 1 else { throw ServerError("ambiguousAppInfo", "Multiple editable AppInfo records.") }
        let info = editable.first
        if version != nil && info == nil && domains.contains("appInfo") {
            throw ServerError("noneditableAppInfo", "No unique editable AppInfo record is available.")
        }
        let target: Payload = [
            "appStoreId": app["id"], "bundleId": local.app["app"]["bundleId"], "platform": platform,
            "version": args["version"], "domains": Payload(domains.joined(separator: ",")),
            "locales": Payload(locales.joined(separator: ",")), "manageCategories": Payload(String(manage)),
        ]
        var snapshot = try await Snapshot("metadata", local, api.authorization.credentials().identity, target)
        var remote: Payload = [
            "app": app.flattened.only(["id", "bundleId", "primaryLocale"]),
            "versions": .array(versions.map(\.flattened).sorted { $0.id < $1.id }),
            "appInfos": .array(infos.map(\.flattened).sorted { $0.id < $1.id }), "version": version?.flattened ?? .null,
            "appInfo": info?.flattened ?? .null,
        ]
        func store(_ items: [Payload], _ family: String) throws {
            for item in items {
                let locale = item.attributes["locale"].text
                let key = family + ":" + item.attributes["locale"].text
                guard locale.matches("^[A-Za-z0-9-]{2,20}$"), !remote.has(key) else {
                    throw ServerError("incompleteSnapshot", "Localization identity is missing or ambiguous.")
                }
                remote[key] = item.flattened
            }
        }
        if let info, domains.contains("appInfo") {
            try await store(
                api.many("/v1/appInfos/\(info.id)/appInfoLocalizations", "appInfoLocalizations", ASCClient.infoFields),
                "info")
        }
        if let version, domains.contains("versionMetadata") {
            try await store(
                api.many(
                    "/v1/appStoreVersions/\(version.id)/appStoreVersionLocalizations", "appStoreVersionLocalizations",
                    ASCClient.textFields), "text")
        }
        if let version, domains.contains("review") {
            let raw = try await api.optional("/v1/appStoreVersions/\(version.id)/appStoreReviewDetail")
            if raw != .null {
                remote["review"] = try ASCClient.resource(raw, "appStoreReviewDetails", ASCClient.reviewFields)
                    .flattened
            }
        }
        if intent.has("categories") { remote = try await categories(remote, intent["categories"], platform.text) }
        for key in intent.object.keys where !remote.has(key) { remote[key] = .null }
        snapshot.remote = remote
        if proposing { snapshot.changes = try metadataChanges(intent, remote, locales) }
        return snapshot
    }
    /// Require a top-level category and all six current relationships before changing either parent.
    private func categories(_ remote: Payload, _ desired: Payload, _ platform: String) async throws -> Payload {
        let fields = [
            "primaryCategory", "secondaryCategory", "primarySubcategoryOne", "primarySubcategoryTwo",
            "secondarySubcategoryOne", "secondarySubcategoryTwo",
        ]
        let query = ASCClient.query([("filter[platforms]", platform), ("exists[parent]", "false")])
        let ids = try await api.many("/v1/appCategories" + query, "appCategories").map(\.id).sorted()
        var result = remote
        result["categoryCatalog"] = Payload(ids)
        for value in desired.object.values {
            guard value != .null else { throw ServerError("categoryClearUnsupported", "Use manual category removal.") }
            guard ids.contains(value.text) else {
                throw ServerError(
                    "unknownCategory", "Use an exact top-level category ID returned by Apple for this platform.")
            }
        }
        if let identifier = remote["appInfo"]["id"].string {
            let raw = try await api.request("/v1/appInfos/" + identifier + "?include=" + fields.joined(separator: ","))[
                "data"]
            guard raw.id == identifier else { throw ServerError("identityMismatch", "Unexpected AppInfo identity.") }
            var categories: Payload = ["id": Payload(identifier)]
            for field in fields {
                let link = raw["relationships"][field]
                guard link.has("data") else {
                    throw ServerError("incompleteSnapshot", "Category relationships were not returned.")
                }
                categories[field] = try link["data"] == .null ? .null : Payload(raw.relation(field, "appCategories"))
            }
            for parent in ["primary", "secondary"]
            where desired.has(parent + "Category") && desired[parent + "Category"] != categories[parent + "Category"] {
                if categories[parent + "SubcategoryOne"] != .null || categories[parent + "SubcategoryTwo"] != .null {
                    throw ServerError(
                        "subcategoryImpact",
                        "Changing this category can clear unmanaged subcategories; resolve manually.")
                }
            }
            result["categories"] = categories
        }
        return result
    }
    /// Preserve approved dependencies for newly created versions and empty companion locales.
    private func metadataChanges(_ intent: Payload, _ remote: Payload, _ locales: [String]) throws -> [Change] {
        let keys = ["version"] + locales.flatMap { ["info:" + $0, "text:" + $0] } + ["review", "categories"]
        var changes: [Change] = []
        for key in keys where intent.has(key) && !remote[key].matchesFields(intent[key]) {
            let before = remote[key]
            let after = intent[key]
            let locale = after["locale"].text
            let initializer = "info:" + locale
            var dependencies: [String] = []
            var affects: [String] = []
            var scope = key.contains(":") ? key : "shared"
            if remote["version"] == .null && key != "version" {
                dependencies.append(Change.identifier("metadata", "version"))
            }
            if key == "version" {
                affects.append("versions")
                if before == .null {
                    affects +=
                        ["appInfo", "appInfos"]
                        + remote.object.keys.filter {
                            $0.hasPrefix("text:") || $0.hasPrefix("info:") || ["review", "categories"].contains($0)
                        }
                }
            }
            if key.hasPrefix("info:") && before == .null {
                guard after.has("name") else {
                    throw ServerError(
                        "creationIncomplete", "Missing app-information localizations require an explicit name.")
                }
                scope += "; Apple may initialize an empty version localization"
                if intent.has("text:" + locale), remote["text:" + locale] == .null { affects.append("text:" + locale) }
            }
            let companion =
                key.hasPrefix("text:") && before == .null && remote[initializer] == .null && intent.has(initializer)
            if companion {
                dependencies.append(Change.identifier("metadata", initializer))
                scope += "; populate only an empty companion initialized by the approved app-info operation"
            }
            changes.append(
                Change(
                    "metadata", key, before, after, scope: scope, dependencies: dependencies, affects: affects,
                    sensitive: key == "review"
                ) { current in
                    if current[key].matchesFields(after) { return }
                    if current[key].id != before.id {
                        guard companion, current[initializer].matchesFields(intent[initializer]),
                            current[key].excluding(["id", "locale"]).object.values.allSatisfy({
                                $0 == .null || $0 == ""
                            })
                        else { throw ServerError("conflict", "Resource identity changed after planning.") }
                    }
                    try await writeMetadata(key, current, after)
                })
        }
        return changes
    }
    /// Select a fixed JSON:API route and preserve immutable identity attributes on patch.
    private func writeMetadata(_ key: String, _ current: Payload, _ values: Payload) async throws {
        let family = String(key.prefix(while: { $0 != ":" }))
        if family == "categories" {
            let identifier = current["appInfo"].id
            guard !identifier.isEmpty else { throw ServerError("missingDependency", "Editable AppInfo is required.") }
            let relationships = Payload.object(values.object.mapValues { .link("appCategories", $0.text) })
            try await api.request(
                "/v1/appInfos/" + identifier, .patch,
                ["data": ["type": "appInfos", "id": Payload(identifier), "relationships": relationships]])
            return
        }
        let type =
            family == "info"
            ? "appInfoLocalizations"
            : family == "text"
                ? "appStoreVersionLocalizations" : family == "review" ? "appStoreReviewDetails" : "appStoreVersions"
        let prior = current[key]
        if !prior.id.isEmpty {
            let patch = values.excluding(["locale", "platform", "versionString"])
            try await api.request(
                "/v1/" + type + "/" + prior.id, .patch,
                ["data": ["type": Payload(type), "id": prior["id"], "attributes": patch]])
        } else {
            let parent = family == "version" ? "app" : family == "info" ? "appInfo" : "version"
            let relation = parent == "version" ? "appStoreVersion" : parent
            let identifier = current[parent].id
            guard !identifier.isEmpty else {
                throw ServerError("missingDependency", "The localization parent must exist and be editable.")
            }
            try await api.request(
                "/v1/" + type, .post,
                [
                    "data": [
                        "type": Payload(type), "attributes": values,
                        "relationships": [relation: .link(relation + "s", identifier)],
                    ]
                ])
        }
    }
}
