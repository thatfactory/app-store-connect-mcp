import Foundation
import HTTPTypes

extension Service {
    var capabilityTypes: [String] {
        catalog.schemas["provisioning"]?["properties"]["primaryBundleId"]["properties"]["capabilities"]["items"][
            "properties"]["capabilityType"]["enum"].strings ?? []
    }
    /// Normalize known portal settings and fail closed on unknown option identities.
    func settings(_ value: Payload) throws -> Payload {
        if value == .null { return .null }
        let invalid = ServerError("invalidResponse", "Capability settings are malformed or duplicated.")
        guard value.isArray, value.array.count <= 10 else { throw invalid }
        var keys = Set<String>()
        let settings = try value.array.map { setting -> Payload in
            guard
                ["ICLOUD_VERSION", "DATA_PROTECTION_PERMISSION_LEVEL", "APPLE_ID_AUTH_APP_CONSENT"].contains(
                    setting["key"].text), keys.insert(setting["key"].text).inserted, setting["options"].isArray,
                setting["options"].array.count <= 20
            else { throw invalid }
            var names = Set<String>()
            let options = try setting["options"].array.map { option in
                guard
                    [
                        "XCODE_5", "XCODE_6", "COMPLETE_PROTECTION", "PROTECTED_UNLESS_OPEN",
                        "PROTECTED_UNTIL_FIRST_USER_AUTH", "PRIMARY_APP_CONSENT",
                    ].contains(option["key"].text), names.insert(option["key"].text).inserted,
                    !option.has("enabled") || option["enabled"].isBool
                else { throw invalid }
                return option.only(["key", "enabled"])
            }
            return ["key": setting["key"], "options": .array(options.sorted { $0["key"].text < $1["key"].text })]
        }
        return .array(settings.sorted { $0["key"].text < $1["key"].text })
    }
    /// Read only the exact bundle and its known, unique capability types.
    func bundleState(_ identifier: String) async throws -> Payload {
        let path = "/v1/bundleIds" + ASCClient.query([("filter[identifier]", identifier)])
        let bundles = try await api.many(path, "bundleIds", ["identifier", "name", "platform"]).filter {
            $0.attributes["identifier"].text == identifier
        }
        guard bundles.count <= 1 else {
            throw ServerError("ambiguousIdentifier", "Apple returned multiple exact bundle matches.")
        }
        guard let bundle = bundles.first else { return ["bundle": .null, "capabilities": []] }
        var seen = Set<String>()
        let capabilities = try await api.list("/v1/bundleIds/\(bundle.id)/bundleIdCapabilities").map { raw -> Payload in
            let item = try ASCClient.resource(raw, "bundleIdCapabilities", ["capabilityType"])
            let type = item.attributes["capabilityType"].text
            guard capabilityTypes.contains(type), seen.insert(type).inserted else {
                throw ServerError("incompleteSnapshot", "Capability identity is unknown or duplicated.")
            }
            return [
                "id": item["id"], "capabilityType": Payload(type), "settings": try settings(raw.attributes["settings"]),
            ]
        }
        return ["bundle": bundle.flattened, "capabilities": .array(capabilities)]
    }
    /// Select only declared bundle IDs and never infer capability deletion.
    func provisioning(_ args: Payload, _ proposing: Bool) async throws -> Snapshot {
        let local = try Repository(
            ["root": args["root"], "domains": ["provisioning"]], config: config, catalog: catalog)
        try local.requireValid()
        let manifest = local.desired["provisioning.json"]
        let bundle = local.app["app"]["bundleId"]
        guard manifest.isObject else {
            throw ServerError("missingProvisioning", "Supply explicit provisioning.json before planning.")
        }
        let all = [manifest["primaryBundleId"].adding(["identifier": bundle])] + manifest["additionalBundleIds"].array
        let ids = args["identifiers"].strings
        guard Set(all.map { $0["identifier"].text }).count == all.count, Set(ids).count == ids.count else {
            throw ServerError("duplicateIdentifier", "Select each declared bundle identifier once.")
        }
        let selected = try ids.map { identifier in
            guard let item = all.first(where: { $0["identifier"].text == identifier }) else {
                throw ServerError(
                    "unmanagedIdentifier", "Every selected identifier must be explicitly declared in provisioning.json."
                )
            }
            try validateProvisioning(item, local.app)
            return item
        }
        var snapshot = try await Snapshot(
            "provisioning", local, api.authorization.credentials().identity,
            ["bundleId": bundle, "identifiers": Payload(ids.joined(separator: ","))])
        for item in selected {
            let identifier = item["identifier"].text
            let key = "bundle:" + identifier
            let state = try await bundleState(identifier)
            let existing = state["bundle"]
            guard existing == .null || existing["platform"] == item["platform"] else {
                throw ServerError(
                    "platformMismatch", "Existing bundle platform differs from the explicit provisioning request.")
            }
            snapshot.remote[key] = existing
            let keys = capabilityTypes.map { "capability:\(identifier):\($0)" }
            for name in keys { snapshot.remote[name] = .null }
            for capability in state["capabilities"].array {
                snapshot.remote["capability:" + identifier + ":" + capability["capabilityType"].text] = capability
            }
            guard proposing else { continue }
            let missing = existing == .null
            if missing {
                let after = item.only(["identifier", "name", "platform"])
                snapshot.changes.append(
                    Change("provisioning", key, .null, after, scope: identifier, affects: keys) { remote in
                        guard remote[key] == .null else {
                            throw ServerError("conflict", "Bundle identity appeared before creation; replan.")
                        }
                        try await api.request(
                            "/v1/bundleIds", .post, ["data": ["type": "bundleIds", "attributes": after]])
                    })
            }
            for capability in item["capabilities"].array {
                let name = "capability:" + identifier + ":" + capability["capabilityType"].text
                let before = snapshot.remote[name]
                if capability.has("settings"),
                    before["settings"].array.contains(where: { $0["key"] != "DATA_PROTECTION_PERMISSION_LEVEL" })
                {
                    throw ServerError("unmanagedCapabilitySettings", "Resolve existing capability settings manually.")
                }
                let after =
                    try capability.has("settings")
                    ? capability.adding(["settings": settings(capability["settings"])]) : capability
                if before.matchesFields(after) { continue }
                snapshot.changes.append(
                    Change(
                        "provisioning", name, before, after, scope: identifier,
                        dependencies: missing ? [Change.identifier("provisioning", key)] : []
                    ) { remote in
                        if remote[name].matchesFields(after) { return }
                        guard !remote[key].id.isEmpty else {
                            throw ServerError("missingDependency", "Bundle registration must be verified first.")
                        }
                        guard before.id == remote[name].id else {
                            throw ServerError("conflict", "Capability identity changed; replan.")
                        }
                        if before == .null {
                            try await api.request(
                                "/v1/bundleIdCapabilities", .post,
                                [
                                    "data": [
                                        "type": "bundleIdCapabilities", "attributes": after,
                                        "relationships": ["bundleId": .link("bundleIds", remote[key].id)],
                                    ]
                                ])
                        } else {
                            try await api.request(
                                "/v1/bundleIdCapabilities/" + before.id, .patch,
                                ["data": ["type": "bundleIdCapabilities", "id": before["id"], "attributes": after]])
                        }
                    })
            }
        }
        snapshot.extra = [
            "impacts": [
                "Capability changes can invalidate existing provisioning profiles across eligible platforms. No signing assets are automatically regenerated.",
                "Push capability registration does not create APNs credentials. Additional service configuration remains separate.",
            ]
        ]
        return snapshot
    }
    /// Reject capability families that require additional service configuration.
    private func validateProvisioning(_ item: Payload, _ app: Payload) throws {
        let platform = item["platform"]
        if item["identifier"] == app["app"]["bundleId"]
            && ((platform == "MAC_OS" && app["platforms"].strings.contains(where: { $0 != "MAC_OS" }))
                || (platform == "IOS" && app["platforms"].strings.contains("MAC_OS")))
        {
            throw ServerError("platformMismatch", "Primary identifier platform must cover declared platforms.")
        }
        var seen = Set<String>()
        for capability in item["capabilities"].array {
            let type = capability["capabilityType"].text
            guard seen.insert(type).inserted else {
                throw ServerError("duplicateCapability", "Manage each capability once.")
            }
            if type == "DATA_PROTECTION" {
                let settings = capability["settings"].array
                guard platform == "IOS", settings.count == 1, let setting = settings.first,
                    setting["key"] == "DATA_PROTECTION_PERMISSION_LEVEL", setting["options"].array.count == 3,
                    setting["options"].array.filter({ $0["enabled"].enabled }).count == 1,
                    Set(setting["options"].array.map { $0["key"].text }) == [
                        "COMPLETE_PROTECTION", "PROTECTED_UNLESS_OPEN", "PROTECTED_UNTIL_FIRST_USER_AUTH",
                    ]
                else {
                    throw ServerError(
                        "unsupportedCapabilitySettings",
                        "Data Protection requires an IOS identifier and exactly one enabled protection class among all three options."
                    )
                }
            } else if !["PUSH_NOTIFICATIONS", "GAME_CENTER", "ASSOCIATED_DOMAINS", "IN_APP_PURCHASE"].contains(type)
                || capability.has("settings")
            {
                throw ServerError(
                    "capabilitySetupRequired", "This capability or setting needs separately verified portal setup.")
            }
        }
    }
}
