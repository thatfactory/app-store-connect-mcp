import Foundation
import HTTPTypes
import Synchronization

extension ASCClient {
    /// Check build parent, version and platform independently of the selected app record.
    func build(_ identifier: String, app: String, platform: String, version: String? = nil) async throws -> Payload {
        let path = "/v1/builds/" + identifier
        let item = try await one(path, "builds", ["version", "processingState", "expired", "usesNonExemptEncryption"])
        guard item.id == identifier, item.attributes["version"].string != nil,
            item.attributes["processingState"].string != nil, item.attributes["expired"].isBool
        else { throw ServerError("incompleteSnapshot", "Selected build metadata is incomplete.") }
        let owner = try await one(path + "/app", "apps")
        let pre = try await one(path + "/preReleaseVersion", "preReleaseVersions", ["platform", "version"])
        guard owner.id == app, pre.attributes["platform"].text == platform,
            version == nil || pre.attributes["version"].text == version
        else { throw ServerError("wrongBuild", "Build must belong to the exact app, platform and marketing version.") }
        return [
            "id": item["id"], "buildNumber": item.attributes["version"],
            "processingState": item.attributes["processingState"], "expired": item.attributes["expired"],
            "usesNonExemptEncryption": item.attributes["usesNonExemptEncryption"].isBool
                ? item.attributes["usesNonExemptEncryption"] : .null, "appId": owner["id"],
            "platform": pre.attributes["platform"], "version": pre.attributes["version"],
        ]
    }
    /// Read all candidate drafts, including non-version items that would broaden submission.
    func submissions(_ app: String) async throws -> Payload {
        let values = try await many("/v1/apps/\(app)/reviewSubmissions", "reviewSubmissions", ["platform", "state"])
        let invalid = ServerError(
            "incompleteSnapshot", "Review submission inventory is incomplete, unknown or exceeds the supported limit.")
        guard values.count <= 100 else { throw invalid }
        var submissions: [Payload] = []
        for item in values {
            guard item.attributes["platform"].string != nil,
                [
                    "READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW", "UNRESOLVED_ISSUES", "CANCELING",
                    "COMPLETING", "COMPLETE",
                ].contains(item.state)
            else { throw invalid }
            let entries = try await list("/v1/reviewSubmissions/\(item.id)/items")
            guard entries.count <= 100 else { throw invalid }
            var seen = Set<String>()
            let items = try entries.map { raw -> Payload in
                let entry = try Self.resource(raw, "reviewSubmissionItems", ["state"])
                guard seen.insert(entry.id).inserted,
                    ["READY_FOR_REVIEW", "ACCEPTED", "APPROVED", "REJECTED", "REMOVED"].contains(entry.state)
                else { throw invalid }
                let identifier =
                    try raw["relationships"]["appStoreVersion"]["data"] == .null
                    ? Payload.null : Payload(raw.relation("appStoreVersion", "appStoreVersions"))
                return entry.flattened.adding(["versionId": identifier])
            }
            submissions.append(item.flattened.adding(["items": .array(items.sorted { $0.id < $1.id })]))
        }
        return .array(submissions.sorted { $0.id < $1.id })
    }
}

extension Service {
    /// Capture readiness evidence and, only on the submission path, enforce exact owner confirmations.
    func submission(_ args: Payload, planning: Bool, proposing: Bool) async throws -> Snapshot {
        let selection: Payload = [
            "root": args["root"], "version": args["version"], "platform": "macOS",
            "domains": ["appInfo", "versionMetadata", "version", "review", "screenshots", "commerce"],
        ]
        let local = try Repository(selection, config: config, catalog: catalog)
        let app = local.app["app"]
        let store = try await api.state(
            app.only(["appStoreId", "bundleId"]).adding(args.only(["platform", "version"])))
        let version = store["version"]
        let identifier = store["app"].id
        let build = try await api.build(
            args["buildId"].text, app: identifier, platform: "MAC_OS", version: args["version"].text)
        let assigned = try await api.optional("/v1/appStoreVersions/\(version.id)/build")
        let current = try assigned == .null ? Payload.null : ASCClient.resource(assigned, "builds")["id"]
        let submissions = try await api.submissions(identifier)
        let commerce = try await commerce(["root": args["root"], "domains": ["price", "availability"]], true)
        let intent = local.metadataIntent(false)
        var release: Payload = [
            "appId": Payload(identifier), "bundleId": app["bundleId"], "versionId": version["id"],
            "versionState": Payload(version.state), "releaseType": version.attributes["releaseType"],
            "earliestReleaseDate": version.attributes["earliestReleaseDate"], "build": build, "currentBuildId": current,
            "review": store["review"], "submissions": submissions, "commerce": commerce.summary ?? .null,
            "commercePriceDrift": Payload(!commerce.changes.isEmpty),
        ]
        if intent.has("review") {
            let raw = try await api.optional("/v1/appStoreVersions/\(version.id)/appStoreReviewDetail")
            let review =
                try raw == .null
                ? Payload.null : ASCClient.resource(raw, "appStoreReviewDetails", ASCClient.reviewFields)
            release["reviewDrift"] = Payload(
                !local.valid || review.id != store["review"].id || !review.attributes.matchesFields(intent["review"]))
        } else {
            release["reviewDrift"] = Payload(!local.valid)
        }
        release = try await releaseEvidence(release, store, local, intent)
        let readiness = Readiness(release: release)
        let checks = readiness.checks(local)
        let target = release.only(["appId", "bundleId"]).adding(args.only(["platform", "version", "buildId"]))
        var snapshot = try Snapshot(
            "submission", local, store["credentialContext"].text, target, remote: ["release": release],
            inputs: ["confirmations": args["manualConfirmations"]])
        snapshot.summary = [
            "checks": .array(checks), "selectedBuild": build.only(["id", "buildNumber", "processingState"]),
            "releaseBehavior": readiness.behavior,
            "existingSubmission": readiness.submitted == .null ? .null : readiness.submitted.only(["id", "state"]),
        ]
        if !planning {
            snapshot.extra = [
                "target": target.adding(build.only(["buildNumber"])), "checks": .array(checks),
                "releaseBehavior": readiness.behavior,
            ]
            return snapshot
        }
        let blocked = checks.filter { $0["status"] == "blocked" }.map { $0["name"].text }
        guard blocked.isEmpty else {
            throw ServerError(
                "releaseBlocked", "Release readiness is blocked by: " + blocked.joined(separator: ", ") + ".")
        }
        guard
            ["privacyDeclarations", "ageRating", "agreementsAndRegionalObligations", "exportCompliance"].allSatisfy({
                args["manualConfirmations"][$0].enabled
            })
        else { throw ServerError("approvalRequired", "Provide all four explicit manual confirmations.") }
        if proposing && readiness.submitted == .null { snapshot.changes = readiness.changes(api) }
        return snapshot
    }
    /// Compare selected values and the actual relationship order, without exporting review text.
    private func releaseEvidence(_ base: Payload, _ store: Payload, _ local: Repository, _ intent: Payload) async throws
        -> Payload
    {
        var release = base
        let versions = store["versionLocalizations"].array
        let infos = store["appInfoLocalizations"].array
        var differences: [String] = []
        var shots: [String] = []
        var locales: [Payload] = []
        func compare(_ key: String, _ actual: Payload) {
            for (field, item) in intent[key].object
            where !["locale", "platform", "versionString"].contains(field) && actual.object[field] != item {
                differences.append(key + "." + field)
            }
        }
        compare("version", store["version"].attributes)
        for language in versions {
            let sets = store["screenshotSets"][language.id].array.filter {
                $0["resource"].attributes["screenshotDisplayType"] == "APP_DESKTOP"
            }
            let desktop: [Payload] = sets.map { item in
                [
                    "id": item["resource"]["id"],
                    "states": Payload(
                        item["screenshots"].array.map { $0.attributes["processingState"].string ?? "UNKNOWN" }),
                ]
            }
            locales.append([
                "id": language["id"], "locale": language.attributes["locale"], "desktopSets": .array(desktop),
            ])
        }
        for locale in local.locales {
            let info = infos.filter { $0.attributes["locale"].text == locale }
            let texts = versions.filter { $0.attributes["locale"].text == locale }
            guard info.count <= 1, texts.count <= 1 else {
                throw ServerError("ambiguousLocale", "Multiple versions of a release locale were returned.")
            }
            compare("info:" + locale, info.first?.attributes ?? .null)
            compare("text:" + locale, texts.first?.attributes ?? .null)
            let expected = local.desired[local.prefix + "/localizations/" + locale + "/screenshots.json"]["sets"][
                "APP_DESKTOP"
            ].strings
            let sets = store["screenshotSets"][texts.first?.id ?? ""].array.filter {
                $0["resource"].attributes["screenshotDisplayType"] == "APP_DESKTOP"
            }
            guard !expected.isEmpty else {
                shots.append(locale + ": missing nonempty APP_DESKTOP manifest")
                continue
            }
            guard sets.count == 1, let item = sets.first else {
                shots.append(locale + ": expected one APP_DESKTOP set")
                continue
            }
            let order = try await api.many(
                "/v1/appScreenshotSets/" + item["resource"].id + "/relationships/appScreenshots", "appScreenshots"
            ).map(\.id)
            let images = item["screenshots"].array
            guard order.count == images.count, order.count == expected.count else {
                shots.append(locale + ": screenshot count differs")
                continue
            }
            for (index, identifier) in order.enumerated() {
                let actual = images.first(where: { $0.id == identifier })?.attributes["sourceFileChecksum"].string?
                    .lowercased()
                if actual == nil || actual != local.images[expected[index]]["md5"].string {
                    shots.append("\(locale): screenshot \(index+1) bytes or order differ")
                }
            }
        }
        release["metadataDrift"] = Payload(differences.sorted())
        release["screenshotDrift"] = Payload(shots.sorted())
        release["locales"] = .array(locales)
        return release
    }
}

extension Readiness {
    /// All submission steps are mandatory and each depends on its predecessor.
    func changes(_ api: ASCClient) -> [Change] {
        let build = release["build"]
        var changes: [Change] = []
        func add(_ action: String, _ before: Payload, _ after: Payload) {
            let previous = Mutex<Payload>(.null)
            let dependencies = changes.last.map { [$0.id] } ?? []
            let scope = build["platform"].text + " " + build["version"].text + "; " + behavior["warning"].text
            changes.append(
                Change(
                    "submission", "release", before, after, scope: scope, kind: "submission",
                    identifier: Change.identifier("submission", action), dependencies: dependencies,
                    payload: Payload(action),
                    verify: { state in
                        Self.verify(action, previous.withLock { $0 }, state["release"])
                    },
                    receipt: { state in
                        let current = Self(release: state["release"])
                        if action == "selectBuild" { return [build.id] }
                        if action == "createItem" { return current.draft["items"].array.map(\.id) }
                        return [current.draft.id, current.submitted.id].filter { !$0.isEmpty }
                    },
                    dispatch: { state in
                        let current = Self(release: state["release"])
                        previous.withLock { $0 = current.release }
                        try await current.execute(action, api)
                    }))
        }
        if release["currentBuildId"] != build["id"] {
            add("selectBuild", release["currentBuildId"], ["buildId": build["id"]])
        }
        if draft == .null {
            add(
                "createSubmission", ["submissionIds": Payload(release["submissions"].array.map(\.id))],
                ["appId": release["appId"], "platform": build["platform"]])
        }
        if draft["items"].array.isEmpty { add("createItem", [], ["versionId": release["versionId"]]) }
        add("submit", draft["state"], ["submitted": true, "releaseType": release["releaseType"]])
        return changes
    }
    /// Submit only the single ready item belonging to this exact app version.
    private func execute(_ action: String, _ api: ASCClient) async throws {
        let version = release["versionId"].text
        guard conflict == .null, submitted == .null else {
            throw ServerError("submissionConflict", "Another submission is active.")
        }
        switch action {
        case "selectBuild":
            try await api.request(
                "/v1/appStoreVersions/" + version + "/relationships/build", .patch, .link("builds", release["build"].id)
            )
        case "createSubmission":
            try await api.request(
                "/v1/reviewSubmissions", .post,
                [
                    "data": [
                        "type": "reviewSubmissions", "attributes": ["platform": release["build"]["platform"]],
                        "relationships": ["app": .link("apps", release["appId"].text)],
                    ]
                ])
        case "createItem":
            guard !draft.id.isEmpty, draft["items"].array.isEmpty else {
                throw ServerError("missingDependency", "Verify a compatible draft submission first.")
            }
            try await api.request(
                "/v1/reviewSubmissionItems", .post,
                [
                    "data": [
                        "type": "reviewSubmissionItems",
                        "relationships": [
                            "reviewSubmission": .link("reviewSubmissions", draft.id),
                            "appStoreVersion": .link("appStoreVersions", version),
                        ],
                    ]
                ])
        default:
            guard draft["items"].array.count == 1, draft["items"].array.first?["versionId"] == release["versionId"],
                release["currentBuildId"] == release["build"]["id"]
            else {
                throw ServerError(
                    "submissionConflict", "Submit only the exact draft containing the selected version item.")
            }
            try await api.request(
                "/v1/reviewSubmissions/" + draft.id, .patch,
                ["data": ["type": "reviewSubmissions", "id": draft["id"], "attributes": ["submitted": true]]])
        }
    }
    /// Check readback against every field outside the approved transition.
    private static func verify(_ action: String, _ before: Payload, _ after: Payload) -> Bool {
        if action == "selectBuild" { return before.adding(["currentBuildId": before["build"]["id"]]) == after }
        let prior = Self(release: before)
        let current = Self(release: after)
        let original = before["submissions"].array
        let new = after["submissions"].array
        let allowed = action == "submit" ? ["versionState", "submissions"] : ["submissions"]
        guard before.excluding(allowed) == after.excluding(allowed) else { return false }
        if action == "createSubmission" {
            guard !current.draft.id.isEmpty, !original.contains(where: { $0.id == current.draft.id }) else {
                return false
            }
            return current.draft["items"].array.isEmpty && new.filter { $0.id != current.draft.id } == original
        }
        guard !prior.draft.id.isEmpty, let item = new.first(where: { $0.id == prior.draft.id }),
            item["items"].array.count == 1, item["items"].array.first?["versionId"] == after["versionId"],
            new.filter({ $0.id != item.id }) == original.filter({ $0.id != item.id })
        else { return false }
        if action == "createItem" {
            return prior.draft["items"].array.isEmpty && item["items"].array.first?["state"] == "READY_FOR_REVIEW"
                && item.excluding(["items"]) == prior.draft.excluding(["items"])
        }
        return ["WAITING_FOR_REVIEW", "IN_REVIEW", "COMPLETING", "COMPLETE"].contains(item["state"].text)
            && item["items"].array.first?.id == prior.draft["items"].array.first?.id
    }
}
