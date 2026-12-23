import Foundation
import HTTPTypes

extension Service {
    /// Capture exactly the requested configuration domains and no distribution actions.
    func betaConfiguration(_ args: Payload, _ proposing: Bool) async throws -> Snapshot {
        try catalog.checkBeta("plan_testflight_configuration", args)
        var domains: [String] = []
        if args.has("groups") { domains.append("testflightGroups") }
        if args.has("locales") { domains.append("testflightLocalizations") }
        if args.has("review") { domains.append("testflightReview") }
        let local = try Repository(
            args.only(["root", "locales"]).adding(["domains": Payload(domains)]), config: config, catalog: catalog)
        try local.requireValid()
        let app = try await api.verifiedApp(local.app["app"])
        let target: Payload = ["appId": app["id"], "bundleId": app.attributes["bundleId"]]
        var snapshot = try await Snapshot(
            "testflightConfiguration", local, api.authorization.credentials().identity, target, rules: "testflight/2")
        var observation: [Payload] = []
        if args.has("groups") {
            let groups = try await api.groups(app.id)
            let internalGroup = groups.contains { $0.attributes["isInternalGroup"].enabled }
            snapshot.remote["internalGroupExists"] = Payload(internalGroup)
            for name in args["groups"].strings {
                let key = "group:" + name
                let declaration = local.desired["testflight/groups.json"]["groups"][name]
                let group = try await api.group(app.id, declaration, groups)
                snapshot.remote[key] = group
                observation.append(["key": Payload(name), "existing": group])
                if proposing && group == .null {
                    guard internalGroup else {
                        throw ServerError(
                            "internalBetaGroupRequired",
                            "Create an internal TestFlight group in App Store Connect before creating an external group."
                        )
                    }
                    let after: Payload = [
                        "name": declaration["name"], "isInternalGroup": false, "publicLinkEnabled": false,
                    ]
                    try snapshot.betaChange(
                        key, app.id, .null, after,
                        verify: { $0[key].matchesFields(after.excluding(["isInternalGroup"])) },
                        dispatch: { _ in
                            try await api.request(
                                "/v1/betaGroups", .post,
                                [
                                    "data": [
                                        "type": "betaGroups", "attributes": after,
                                        "relationships": ["app": .link("apps", app.id)],
                                    ]
                                ])
                        })
                }
            }
        }
        if args.has("locales") {
            let fields = [
                "locale", "description", "feedbackEmail", "marketingUrl", "privacyPolicyUrl", "tvOsPrivacyPolicy",
            ]
            let values = try await api.many("/v1/apps/\(app.id)/betaAppLocalizations", "betaAppLocalizations", fields)
            for locale in args["locales"].strings {
                let desired = local.resolved(local.desired["testflight/localizations/\(locale).json"])
                try snapshot.localized(api, "appLocale:" + locale, app.id, locale, desired, values, proposing)
            }
        }
        if args.has("review") {
            var values = local.resolved(local.desired["testflight/review.json"])
            if local.desired.has("testflight/review-notes.txt") {
                values["notes"] = local.desired["testflight/review-notes.txt"]
            }
            let raw = try await api.optional("/v1/apps/\(app.id)/betaAppReviewDetail")
            guard raw != .null else {
                throw ServerError("betaReviewDetailMissing", "Create beta review details in App Store Connect first.")
            }
            let item = try ASCClient.resource(raw, "betaAppReviewDetails", ASCClient.reviewFields)
            try snapshot.localized(api, "review", app.id, nil, values, [item], proposing)
        }
        snapshot.summary = [
            "groups": .array(observation), "internalGroupExists": snapshot.remote["internalGroupExists"],
            "locales": Payload(args["locales"].strings), "review": Payload(args["review"].enabled),
        ]
        return snapshot
    }
    /// Capture one distribution action and bind all requested build-note hashes to this app.
    func betaDistribution(_ args: Payload, _ proposing: Bool) async throws -> Snapshot {
        try catalog.checkBeta("plan_testflight_distribution", args)
        let local = try Repository(
            ["root": args["root"], "domains": ["testflightGroups"]], config: config, catalog: catalog)
        try local.requireValid()
        let app = try await api.verifiedApp(local.app["app"])
        let groupName = args["groupKey"].text
        let action = args["action"].text
        let declaration = local.desired["testflight/groups.json"]["groups"][groupName]
        let group = try await api.group(app.id, declaration, api.groups(app.id))
        guard group != .null else {
            throw ServerError(
                "betaGroupMissing", "Create the selected external group through an approved configuration plan first.")
        }
        let key = "group:" + groupName
        let target: Payload = [
            "appId": app["id"], "bundleId": app.attributes["bundleId"], "groupKey": Payload(groupName),
            "groupId": group["id"], "action": args["action"],
        ]
        let identity = try await api.authorization.credentials().identity
        let domain = "testflightDistribution"
        var snapshot = try Snapshot(domain, local, identity, target, remote: [key: group], rules: "testflight/2")
        var summary: Payload = ["action": args["action"], "group": group]
        if action == "publicLink" {
            let policy = declaration["publicLink"]
            guard policy.isObject else {
                throw ServerError(
                    "publicLinkUnmanaged", "Declare an explicit public link policy for the selected group.")
            }
            var desired: Payload = ["publicLinkEnabled": policy["enabled"]]
            if policy.has("testerLimit") {
                desired = desired.adding(["publicLinkLimitEnabled": true, "publicLinkLimit": policy["testerLimit"]])
            }
            if policy["enabled"].enabled {
                let members = try await api.members(group.id)
                snapshot.remote["assignedBuilds"] = Payload(members)
                summary = summary.adding([
                    "assignedBuildCount": Payload(members.count),
                    "publicEnrollmentScope": "All installable builds assigned to this group",
                ])
            }
            let changes = desired.diff(group)
            let after = group.adding(changes)
            if proposing && !changes.object.isEmpty {
                try snapshot.betaChange(
                    key, group.id, group, after, verify: { $0[key].matchesFields(after) },
                    dispatch: { _ in
                        try await api.request(
                            "/v1/betaGroups/" + group.id, .patch,
                            ["data": ["type": "betaGroups", "id": group["id"], "attributes": changes]])
                    })
            }
        } else {
            let members = try await api.members(group.id)
            let selected = action == "attach" ? args["builds"].array : [args["build"]]
            var observations: [Payload] = []
            var inputs = local.files.hashes
            for item in selected {
                let build = try await api.betaBuild(local.app, item, Payload(members.contains(item["buildId"].text)))
                snapshot.remote = snapshot.remote.adding(build.fields)
                observations.append(build.observation)
                if proposing { try build.eligible(snapshot.remote) }
                let start = snapshot.changes.count
                if args.has("locales") {
                    guard
                        let platform = Repository.platforms.first(where: { $0.value == build.identity["platform"].text }
                        )?.key
                    else { throw ServerError("wrongBuildPlatform", "Unsupported platform.") }
                    let version = build.identity["version"]
                    let notes = try Repository(
                        [
                            "root": Payload(local.files.root), "domains": ["testflightBuildNotes"],
                            "platform": Payload(platform), "version": version, "locales": args["locales"],
                        ], config: config, catalog: catalog)
                    try notes.requireValid()
                    for (path, hash) in notes.files.hashes.object {
                        if inputs.has(path) && inputs[path] != hash {
                            throw ServerError("inputChanged", "Selected TestFlight inputs changed during capture.")
                        }
                        inputs[path] = hash
                    }
                    let existing = try await api.many(
                        "/v1/builds/\(build.identifier)/betaBuildLocalizations", "betaBuildLocalizations",
                        ["locale", "whatsNew"])
                    for locale in args["locales"].strings {
                        let text = notes.desired["testflight/build-notes/\(platform)/\(version.text)/\(locale).txt"]
                        try snapshot.localized(
                            api, build.prefix + "notes:" + locale, build.identifier, locale, ["whatsNew": text],
                            existing, proposing)
                    }
                }
                if proposing { try snapshot.buildChanges(api, build, item, group, key, action, start) }
            }
            summary = summary.adding([
                "notificationScope": "All assigned testers of the exact build", "builds": .array(observations),
            ])
            var bound = try Snapshot(
                domain, local, identity, target, remote: snapshot.remote, rules: "testflight/2", inputs: inputs)
            bound.changes = snapshot.changes
            snapshot = bound
        }
        snapshot.summary = summary
        return snapshot
    }
}

extension JSONValue {
    /// Compare only fields the caller selected.
    func diff(_ prior: Payload) -> Payload { .object(object.filter { prior.object[$0.key] != $0.value }) }
}

extension Snapshot {
    /// Preserve stable TestFlight IDs, redaction and precise side-effect scopes.
    mutating func betaChange(
        _ key: String, _ scope: String, _ before: Payload, _ after: Payload, create: Bool? = nil,
        sensitive: Bool = false, dependencies: [String] = [], affects: [String] = [],
        receipt: (@Sendable (Payload) -> [String])? = nil, verify: @escaping @Sendable (Payload) -> Bool,
        dispatch: @escaping @Sendable (Payload) async throws -> Void
    ) throws {
        let identifier = try "op-" + Payload([domain, scope, key]).encoded().sha256.prefix(24)
        changes.append(
            Change(
                domain, key, before, after, scope: scope, kind: (create ?? (before == .null)) ? "create" : "update",
                identifier: identifier, dependencies: dependencies, affects: affects, sensitive: sensitive,
                verify: verify, receipt: receipt, dispatch: dispatch))
    }
    /// Capture a single independently managed app locale, build locale or secret review detail.
    mutating func localized(
        _ api: ASCClient, _ key: String, _ parent: String, _ locale: String?, _ desired: Payload, _ values: [Payload],
        _ proposing: Bool
    ) throws {
        if locale != nil && values.contains(where: { $0.attributes["locale"].string == nil }) {
            throw ServerError("incompleteSnapshot", "Apple omitted a TestFlight locale.")
        }
        let matches = values.filter { locale == nil || $0.attributes["locale"].string == locale }
        guard matches.count <= 1 else {
            throw ServerError(
                "ambiguousBetaLocalization", "Multiple Apple resources match a selected TestFlight locale.")
        }
        let identifier = matches.first?.id
        let before: Payload =
            matches.first.map { item in
                .object(
                    Dictionary(
                        uniqueKeysWithValues: desired.object.keys.map { field in (field, item.attributes[field]) }))
            } ?? .null
        remote[key] = identifier.map { ["id": Payload($0), "attributes": before] } ?? .null
        let attributes = desired.diff(before)
        if !proposing || attributes.object.isEmpty { return }
        let app = domain == "testflightConfiguration"
        let type = locale == nil ? "betaAppReviewDetails" : app ? "betaAppLocalizations" : "betaBuildLocalizations"
        let scope = locale.map { parent + "/" + $0 } ?? parent
        try betaChange(
            key, scope, before, desired, sensitive: locale == nil || desired.has("feedbackEmail"),
            verify: { state in
                let item = state[key]
                return !item.id.isEmpty && (identifier == nil || item.id == identifier) && item.attributes == desired
            },
            dispatch: { _ in
                if let identifier {
                    try await api.request(
                        "/v1/\(type)/" + identifier, .patch,
                        ["data": ["type": Payload(type), "id": Payload(identifier), "attributes": attributes]])
                } else if let locale {
                    let field = app ? "app" : "build"
                    try await api.request(
                        "/v1/" + type, .post,
                        [
                            "data": [
                                "type": Payload(type), "attributes": attributes.adding(["locale": Payload(locale)]),
                                "relationships": [field: .link(field + "s", parent)],
                            ]
                        ])
                } else {
                    throw ServerError(
                        "betaReviewDetailMissing", "Create beta review details in App Store Connect first.")
                }
            })
    }
    /// Keep attachment, review submission, and tester notification as independent approvals.
    mutating func buildChanges(
        _ api: ASCClient, _ build: BetaBuild, _ selection: Payload, _ group: Payload, _ groupKey: String,
        _ action: String, _ start: Int
    ) throws {
        let identifier = build.identifier
        let detail = build.prefix + "detail"
        let external = build.prefix + "external"
        let review = build.prefix + "review"
        let membership = build.prefix + "membership"
        if action == "attach" {
            let notify = selection["autoNotifyEnabled"]
            if selection.has("autoNotifyEnabled") && notify != build.detail["autoNotifyEnabled"] {
                try betaChange(
                    detail, identifier, build.detail["autoNotifyEnabled"], notify, create: false,
                    affects: [external, review],
                    verify: { $0[detail].id == build.detail.id && $0[detail]["autoNotifyEnabled"] == notify },
                    dispatch: { _ in
                        try await api.request(
                            "/v1/buildBetaDetails/" + build.detail.id, .patch,
                            [
                                "data": [
                                    "type": "buildBetaDetails", "id": build.detail["id"],
                                    "attributes": ["autoNotifyEnabled": notify],
                                ]
                            ])
                    })
            }
            if !build.member.enabled {
                try betaChange(
                    membership, group.id + "/" + identifier, false, true, create: true,
                    dependencies: changes.dropFirst(start).map(\.id), affects: [external, review],
                    receipt: { _ in [group.id, identifier] },
                    verify: { $0[membership].enabled && $0[groupKey].id == group.id },
                    dispatch: { state in
                        try build.eligible(state)
                        try await api.request(
                            "/v1/betaGroups/\(group.id)/relationships/builds", .post,
                            ["data": [["type": "builds", "id": Payload(identifier)]]])
                    })
            }
            return
        }
        guard build.member.enabled else {
            throw ServerError(
                "betaBuildMembershipRequired",
                "Attach the exact build to the selected external group before submitting or notifying.")
        }
        if action == "submit" {
            guard build.review == .null, build.external == "READY_FOR_BETA_SUBMISSION" else { return }
            try betaChange(
                review, identifier, .null, "submitExactBuild", affects: [external],
                verify: {
                    ["WAITING_FOR_REVIEW", "IN_REVIEW", "APPROVED", "REJECTED"].contains($0[review]["state"].text)
                },
                dispatch: { _ in
                    try await api.request(
                        "/v1/betaAppReviewSubmissions", .post,
                        [
                            "data": [
                                "type": "betaAppReviewSubmissions",
                                "relationships": ["build": .link("builds", identifier)],
                            ]
                        ])
                })
        } else if action == "notify" && build.external != "IN_BETA_TESTING" {
            guard build.review["state"] == "APPROVED",
                ["BETA_APPROVED", "READY_FOR_BETA_TESTING"].contains(build.external.text),
                build.detail["autoNotifyEnabled"] == false
            else {
                throw ServerError(
                    "betaNotificationBlocked",
                    "Manual notification requires an approved build awaiting distribution with auto-notify explicitly off."
                )
            }
            try betaChange(
                external, identifier, build.external, "IN_BETA_TESTING", create: true, receipt: { _ in [identifier] },
                verify: { $0[external] == "IN_BETA_TESTING" },
                dispatch: { _ in
                    try await api.request(
                        "/v1/buildBetaNotifications", .post,
                        [
                            "data": [
                                "type": "buildBetaNotifications",
                                "relationships": ["build": .link("builds", identifier)],
                            ]
                        ])
                })
        }
    }
}
