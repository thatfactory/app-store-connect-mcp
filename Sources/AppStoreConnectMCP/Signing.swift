import Foundation
import HTTPTypes

/// One sensitive signing action, with exact inventory and relationship postconditions.
struct Signing: Sendable {
    let action: Payload
    let before: Payload
    let csr: Payload
    var type: String { action["type"].text }
    var family: String {
        type.hasSuffix("Certificate") ? "certificate" : type.hasSuffix("Device") ? "device" : "profile"
    }
    var identifier: String { action[family + "Id"].text }
    var affected: [String] {
        before["profiles"].array.filter { $0["certificateIds"].strings.contains(identifier) }.map(\.id)
    }
    var attributes: Payload { action.only(["name", "status"]) }
    var kind: String { type == "updateDevice" ? "update" : identifier.isEmpty ? "create" : "remove" }
    /// Include reviewed relationships and revocation impact while suppressing CSR contents and device identities.
    var summary: Payload {
        let base: Payload = ["action": Payload(type)]
        switch type {
        case "createCertificate":
            let active = before["certificates"].array.filter {
                $0["certificateType"] == action["certificateType"] && $0["activated"].enabled && Self.active($0)
            }
            return base.adding([
                "certificateType": action["certificateType"], "activeSameType": Payload(active.count),
                "csr": csr.only(["bits", "algorithm", "curve"]),
                "accountLimit": "Apple enforces account-specific quotas; no certificate is automatically revoked.",
            ])
        case "revokeCertificate":
            return base.adding([
                "certificateId": Payload(identifier), "affectedProfileCount": Payload(affected.count),
                "affectedProfileIds": Payload(affected),
                "impact": "Revocation may affect other apps and profiles; no replacement is generated.",
            ])
        case "createProfile":
            return base.adding(action.only(["profileType", "bundleId", "certificateIds", "deviceIds"])).adding([
                "impact":
                    "Creates exactly the reviewed relationships; capabilities never recreate profiles automatically."
            ])
        case "registerDevice":
            return base.adding([
                "name": action["name"], "platform": action["platform"],
                "udidFingerprint": Payload(Data(action["udid"].text.utf8).sha256),
                "impact": "Registers exactly the reviewed device identity.",
            ])
        case "updateDevice":
            return base.adding([
                "deviceId": Payload(identifier), "changes": attributes,
                "impact": "Changes only the exact selected device.",
            ])
        default:
            return base.adding([
                "profileId": Payload(identifier),
                "impact": "Deletes one exact profile; original bytes cannot be restored without recreation.",
            ])
        }
    }
    /// Check actual certificate expiration even if the portal still calls it active.
    static func active(_ item: Payload) -> Bool {
        let string = item["expirationDate"].text
        let date =
            (try? Date(string, strategy: .iso8601))
            ?? (try? Date(string, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        return (date ?? .distantPast) > Date()
    }
    /// Require exact compatible certificates and the applicable device subset.
    func checkProfile(_ api: ASCClient) async throws {
        let profile = action["profileType"].text
        let platform = profile.hasPrefix("MAC_CATALYST_") ? "UNIVERSAL" : profile.hasPrefix("MAC_") ? "MAC_OS" : "IOS"
        let devices = profile.hasSuffix("DEVELOPMENT") || profile.hasSuffix("ADHOC")
        let certificates =
            profile.hasSuffix("DEVELOPMENT")
            ? ["DEVELOPMENT", platform == "MAC_OS" ? "MAC_APP_DEVELOPMENT" : "IOS_DEVELOPMENT"]
            : profile.hasSuffix("DIRECT")
                ? ["DEVELOPER_ID_APPLICATION", "DEVELOPER_ID_APPLICATION_G2"]
                : ["DISTRIBUTION", platform == "MAC_OS" ? "MAC_APP_DISTRIBUTION" : "IOS_DISTRIBUTION"]
        let bundle = try await api.one("/v1/bundleIds/" + action["bundleId"].text, "bundleIds", ["platform"])
        guard bundle["id"] == action["bundleId"], [platform, "UNIVERSAL"].contains(bundle.attributes["platform"].text)
        else {
            throw ServerError("incompatibleProfile", "Profile type is incompatible with the exact bundle platform.")
        }
        for family in ["certificateIds", "deviceIds"]
        where Set(action[family].strings).count != action[family].strings.count {
            throw ServerError("duplicateSelection", "Choose every certificate and device once.")
        }
        for identifier in action["certificateIds"].strings {
            guard let item = before["certificates"].array.first(where: { $0.id == identifier }),
                item["activated"].enabled, Self.active(item), certificates.contains(item["certificateType"].text),
                [platform, "UNIVERSAL"].contains(item["platform"].text)
            else {
                throw ServerError(
                    "incompatibleCertificate",
                    "Every chosen certificate must be active, unexpired, exact, and compatible with the requested profile type."
                )
            }
        }
        let ids = action["deviceIds"].strings
        guard devices == !ids.isEmpty,
            ids.allSatisfy({ identifier in
                before["devices"].array.contains(where: {
                    $0.id == identifier && $0["status"] == "ENABLED"
                        && [platform, "UNIVERSAL"].contains($0["platform"].text)
                })
            })
        else {
            throw ServerError(
                "incompatibleDevice", "Select explicitly enabled devices only for compatible profile types.")
        }
    }
    /// Return no operation when the requested device already matches.
    func needed() throws -> Bool {
        if !identifier.isEmpty {
            guard let existing = before[family + "s"].array.first(where: { $0.id == identifier }) else {
                throw ServerError("resourceNotFound", "Select an existing exact resource.")
            }
            if type == "updateDevice" {
                guard !attributes.object.isEmpty else {
                    throw ServerError("emptyUpdate", "Select a device name or status change.")
                }
                return !existing.matchesFields(attributes)
            }
        }
        if type == "registerDevice" {
            let matches = before["devices"].array.filter { $0["udid"] == action["udid"] }
            if !matches.isEmpty {
                guard matches.count == 1,
                    matches.first?.matchesFields(action.only(["name", "platform"]).adding(["status": "ENABLED"]))
                        == true
                else { throw ServerError("deviceConflict", "UDID already exists with different identity or status.") }
                return false
            }
        }
        if type == "createProfile", before["profiles"].array.contains(where: { $0["name"] == action["name"] }) {
            throw ServerError("profileConflict", "Profile name already exists.")
        }
        return true
    }
    /// Bind new identities by comparing the full before and after inventories.
    func created(_ current: Payload) -> [Payload] {
        let prior = Set(before[family + "s"].array.map(\.id))
        return current[family + "s"].array.filter { !prior.contains($0.id) }
    }
    /// Verify that only the approved resource and expected invalidations changed.
    func verify(_ current: Payload) -> Bool {
        var expected = before
        if kind == "create" {
            let added = created(current)
            guard added.count == 1, let item = added.first else { return false }
            switch type {
            case "createCertificate":
                guard item["certificateType"] == action["certificateType"], item["activated"].enabled,
                    item["publicKeyFingerprint"] == csr["fingerprint"]
                else { return false }
            case "registerDevice":
                guard item.matchesFields(action.only(["udid", "name", "platform"]).adding(["status": "ENABLED"])) else {
                    return false
                }
            default:
                guard item.matchesFields(action.only(["name", "profileType", "bundleId"])),
                    item["deviceIds"].strings == action["deviceIds"].strings.sorted(),
                    item["certificateIds"].strings == action["certificateIds"].strings.sorted()
                else { return false }
            }
            expected[family + "s"] = .array((before[family + "s"].array + added).sorted { $0.id < $1.id })
        } else if kind == "update" {
            expected["devices"] = .array(
                before["devices"].array.map { $0.id == identifier ? $0.adding(attributes) : $0 })
        } else {
            expected[family + "s"] = .array(before[family + "s"].array.filter { $0.id != identifier })
            if type == "revokeCertificate" {
                expected["profiles"] = .array(
                    before["profiles"].array.map { item in
                        if affected.contains(item.id),
                            current["profiles"].array.contains(where: {
                                $0.id == item.id && $0["profileState"] == "INVALID"
                            })
                        {
                            return item.adding(["profileState": "INVALID"])
                        }
                        return item
                    })
            }
        }
        return expected == current
    }
    /// Dispatch exactly one route with only the fields supported for the selected action.
    func execute(_ api: ASCClient) async throws {
        let path = "/v1/" + family + "s"
        if kind == "remove" {
            try await api.request(path + "/" + identifier, .delete)
            return
        }
        var data: Payload = ["type": Payload(family + "s")]
        switch type {
        case "createCertificate":
            data["attributes"] = ["certificateType": action["certificateType"], "csrContent": csr["pem"]]
        case "registerDevice": data["attributes"] = action.only(["name", "udid", "platform"])
        case "updateDevice":
            data["id"] = Payload(identifier)
            data["attributes"] = attributes
        case "createProfile":
            data["attributes"] = action.only(["name", "profileType"])
            data["relationships"] = ["bundleId": .link("bundleIds", action["bundleId"].text)]
            for family in ["certificate", "device"] where !action[family + "Ids"].array.isEmpty {
                data["relationships"][family + "s"] = [
                    "data": .array(action[family + "Ids"].array.map { ["type": Payload(family + "s"), "id": $0] })
                ]
            }
        default: throw ServerError("invalidPlan", "Unknown signing action.")
        }
        try await api.request(
            kind == "update" ? path + "/" + identifier : path, kind == "update" ? .patch : .post, ["data": data])
    }
}

extension Service {
    /// Capture signing actions without requiring a listing manifest.
    func signing(_ args: Payload, _ proposing: Bool) async throws -> Snapshot {
        let files = try RepositoryFiles(args["root"].text, config.roots)
        let action = args["action"]
        var csr: Payload = .null
        if action["type"] == "createCertificate",
            let data = try files.read(action["csrPath"].text, required: true, limit: 65536)
        {
            csr = try SigningMaterial.csr(data)
        }
        let inventory = try await api.inventory()
        let signing = Signing(action: action, before: inventory, csr: csr)
        if signing.type == "createProfile" { try await signing.checkProfile(api) }
        var snapshot = try await Snapshot(
            files: files, account: api.authorization.credentials().identity, action: action, family: signing.family,
            inventory: inventory)
        snapshot.summary = signing.summary
        if proposing, try signing.needed() {
            snapshot.changes = [
                Change(
                    "signing", "inventory", inventory, action, scope: "explicit " + signing.type, kind: signing.kind,
                    identifier: Change.identifier("signing", signing.type), sensitive: true, payload: csr,
                    verify: { signing.verify($0["inventory"]) },
                    receipt: { signing.created($0["inventory"]).map(\.id) },
                    dispatch: { _ in try await signing.execute(api) }
                )
            ]
        }
        return snapshot
    }
}
