import Foundation

extension ASCClient {
    /// Load group identities without reading public links.
    func groups(_ app: String) async throws -> [Payload] {
        let result = try await many(
            "/v1/apps/\(app)/betaGroups" + Self.query([("fields[betaGroups]", "name,isInternalGroup")]), "betaGroups",
            ["name", "isInternalGroup"])
        guard result.allSatisfy({ $0.attributes["name"].string != nil && $0.attributes["isInternalGroup"].isBool })
        else { throw ServerError("incompleteSnapshot", "Apple omitted a TestFlight group name or audience.") }
        return result
    }
    /// Never silently adopt a renamed pinned group or an internal group.
    func group(_ app: String, _ declaration: Payload, _ groups: [Payload]) async throws -> Payload {
        guard declaration.isObject else {
            throw ServerError("unknownBetaGroup", "Select an explicitly declared group key in testflight/groups.json.")
        }
        let matches = groups.filter { $0.attributes["name"] == declaration["name"] }
        guard matches.count <= 1 else {
            throw ServerError("ambiguousBetaGroup", "Multiple Apple groups have the exact declared name.")
        }
        if let pinned = declaration["groupId"].string, pinned != matches.first?.id {
            throw ServerError(
                "betaGroupIdentityMismatch", "Pinned group ID and declared name do not agree in this app.")
        }
        guard let match = matches.first else { return .null }
        guard !match.attributes["isInternalGroup"].enabled else {
            throw ServerError("internalBetaGroupCollision", "The declared name belongs to an internal group.")
        }
        return try await groupDetail(app, match.flattened, link: false)
    }
    /// Fetch a public join URL only when it was explicitly requested.
    func groupDetail(_ app: String, _ group: Payload, link: Bool) async throws -> Payload {
        let fields =
            ["name", "isInternalGroup", "publicLinkEnabled", "publicLinkLimitEnabled", "publicLinkLimit", "app"]
            + (link ? ["publicLink"] : [])
        let path =
            "/v1/betaGroups/" + group.id
            + Self.query([
                ("include", "app"), ("fields[betaGroups]", fields.joined(separator: ",")), ("fields[apps]", "bundleId"),
            ])
        let raw = try await request(path)["data"]
        let item = try Self.resource(raw, "betaGroups", fields)
        let value = item.attributes
        guard item.id == group.id, value["name"] == group["name"], value["isInternalGroup"] == false,
            try raw.relation("app", "apps") == app
        else {
            throw ServerError(
                "betaGroupIdentityMismatch", "The external group no longer matches the verified app, name and ID.")
        }
        guard value["publicLinkEnabled"].isBool,
            value["publicLinkLimitEnabled"] == .null || value["publicLinkLimitEnabled"].isBool,
            value["publicLinkLimit"] == .null || (value["publicLinkLimit"].integer ?? -1) >= 0
        else { throw ServerError("incompleteSnapshot", "The selected group is missing public enrollment status.") }
        if link {
            let url = value["publicLinkEnabled"].enabled ? value["publicLink"] : Payload.null
            if value["publicLinkEnabled"].enabled
                && !url.text.matches(#"(?i)^https://testflight\.apple\.com/join/[a-z0-9]+$"#)
            {
                throw ServerError(
                    "publicLinkUnavailable", "Apple has not returned a usable public TestFlight join link.")
            }
            return [
                "appId": Payload(app), "groupId": item["id"], "publicLinkEnabled": value["publicLinkEnabled"],
                "joinLink": url,
            ]
        }
        return [
            "id": item["id"], "name": value["name"], "publicLinkEnabled": value["publicLinkEnabled"],
            "publicLinkLimitEnabled": value["publicLinkLimitEnabled"], "publicLinkLimit": value["publicLinkLimit"],
        ]
    }
    /// Observe builds assigned to this exact verified group.
    func members(_ identifier: String) async throws -> [String] {
        try await many(
            "/v1/betaGroups/" + identifier + "/builds" + Self.query([("fields[builds]", "version")]), "builds"
        ).map(\.id).sorted()
    }
}

extension Service {
    /// Read group, membership and external review status as independent facts.
    func betaState(_ args: Payload, link: Bool) async throws -> Payload {
        let local = try Repository(
            ["root": args["root"], "domains": args.has("groupKey") ? ["testflightGroups"] : []], config: config,
            catalog: catalog)
        try local.requireValid()
        let app = try await api.verifiedApp(local.app["app"])
        let groups = try await api.groups(app.id)
        let key = args["groupKey"].text
        let group =
            try await key.isEmpty
            ? Payload.null : api.group(app.id, local.desired["testflight/groups.json"]["groups"][key], groups)
        if link {
            guard group != .null else {
                throw ServerError(
                    "betaGroupMissing",
                    "Create the selected external group through an approved configuration plan first.")
            }
            return try await api.groupDetail(app.id, group, link: true)
        }
        let members = try await group != .null && !args["builds"].array.isEmpty ? api.members(group.id) : []
        var builds: [Payload] = []
        for item in args["builds"].array {
            let member: Payload = key.isEmpty ? .null : Payload(members.contains(item["buildId"].text))
            builds.append(try await api.betaBuild(local.app, item, member).observation)
        }
        return [
            "appId": app["id"], "bundleId": app.attributes["bundleId"], "groupKey": args["groupKey"], "group": group,
            "internalGroupExists": Payload(groups.contains(where: { $0.attributes["isInternalGroup"].enabled })),
            "builds": .array(builds),
        ]
    }
}

extension Catalog {
    /// Preserve strict runtime checks for discriminated unions and unique refinements absent from the legacy wire schema.
    func checkBeta(_ name: String, _ args: Payload) throws {
        let invalid = ServerError("invalidArguments", "Select an explicit valid TestFlight scope.")
        for field in ["groups", "locales"] where Set(args[field].strings).count != args[field].array.count {
            throw invalid
        }
        if name == "plan_testflight_configuration" && !args.has("groups") && !args.has("review") && !args.has("locales")
        {
            throw invalid
        }
        if Set(args["builds"].array.map { $0["buildId"].text }).count != args["builds"].array.count { throw invalid }
        guard name == "plan_testflight_distribution" else { return }
        let base = args.only(["root", "groupKey"])
        _ = try arguments("get_testflight_join_link", base)
        let keys: Set<String> = ["root", "groupKey", "action"]
        let actual = Set(args.object.keys)
        switch args["action"] {
        case "publicLink": guard actual == keys else { throw invalid }
        case "attach":
            guard actual.isSubset(of: keys.union(["builds", "locales"])), !args["builds"].array.isEmpty else {
                throw invalid
            }
            if args.has("locales") {
                _ = try arguments("plan_testflight_configuration", args.only(["root", "locales"]))
            }
            var builds: [Payload] = []
            for item in args["builds"].array {
                if item.has("autoNotifyEnabled") && !item["autoNotifyEnabled"].isBool { throw invalid }
                builds.append(item.excluding(["autoNotifyEnabled"]))
            }
            _ = try arguments("get_testflight_state", base.adding(["builds": .array(builds)]))
        case "submit", "notify":
            guard actual == keys.union(["build"]) else { throw invalid }
            _ = try arguments("get_testflight_state", base.adding(["builds": [args["build"]]]))
        default: throw invalid
        }
    }
}
