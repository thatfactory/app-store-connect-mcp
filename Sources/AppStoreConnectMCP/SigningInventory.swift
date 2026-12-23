import Foundation

extension ASCClient {
    /// Validate complete signing inventory, including profile relationships and certificate key identity.
    func inventory() async throws -> Payload {
        let invalid = ServerError("incompleteSnapshot", "Provisioning resource metadata is incomplete or malformed.")
        let date = #"^\d{4}-\d{2}-\d{2}T"#
        let name = "^.{1,200}$"
        let kind = "^[A-Z_]+$"
        func fields(_ raw: Payload, _ family: String, _ patterns: [String: String]) throws -> Payload {
            let item = try Self.resource(raw, family, Array(patterns.keys))
            for (field, pattern) in patterns {
                guard let value = item.attributes[field].string, value.utf16.count <= 500, value.matches(pattern) else {
                    throw invalid
                }
            }
            return item.flattened
        }
        let certificates = try await list("/v1/certificates").map { raw -> Payload in
            var item = try fields(
                raw, "certificates",
                [
                    "name": name, "certificateType": kind, "platform": kind, "expirationDate": date,
                    "serialNumber": "^[A-Fa-f0-9:]+$",
                ])
            guard raw.attributes["activated"].isBool else { throw invalid }
            item["activated"] = raw.attributes["activated"]
            item["publicKeyFingerprint"] = .null
            if let encoded = raw.attributes["certificateContent"].string {
                guard encoded.count <= 131072, let bytes = Data(base64Encoded: encoded),
                    let key = try? SigningMaterial.certificate(bytes)
                else { throw invalid }
                item["publicKeyFingerprint"] = Payload(key)
            }
            return item
        }
        let devices = try await list("/v1/devices").map {
            try fields(
                $0, "devices",
                [
                    "name": name, "platform": kind, "udid": "^[A-Za-z0-9-]{8,100}$", "deviceClass": kind,
                    "status": "^(ENABLED|DISABLED)$", "model": name, "addedDate": date,
                ])
        }
        let profiles = try await list("/v1/profiles?include=bundleId,certificates,devices").map { raw -> Payload in
            var item = try fields(
                raw, "profiles",
                [
                    "name": name, "platform": kind, "profileType": kind, "profileState": "^(ACTIVE|INVALID)$",
                    "uuid": "^[A-Fa-f0-9-]{8,100}$", "createdDate": date, "expirationDate": date,
                ])
            item["bundleId"] = Payload(try raw.relation("bundleId", "bundleIds"))
            for family in ["certificate", "device"] {
                let relation = raw["relationships"][family + "s"]["data"]
                guard relation.isArray, relation.array.count <= 500 else { throw invalid }
                let ids = try relation.array.map { try Self.resource($0, family + "s").id }
                guard Set(ids).count == ids.count else { throw invalid }
                item[family + "Ids"] = Payload(ids.sorted())
            }
            return item
        }
        guard certificates.count <= 1000, profiles.count <= 1000 else { throw invalid }
        var result: Payload = [:]
        for (family, items) in ["certificates": certificates, "profiles": profiles, "devices": devices] {
            guard Set(items.map(\.id)).count == items.count else { throw invalid }
            result[family] = .array(items.sorted { $0.id < $1.id })
        }
        return result
    }
    /// Never return raw device, serial or profile identifiers to a discovery caller.
    func publicInventory(_ args: Payload) async throws -> Payload {
        let inventory = try await inventory()
        let selected = Set(args["ids"].strings)
        var found = Set<String>()
        var result: Payload = [:]
        for (family, key) in ["certificates": "serialNumber", "profiles": "uuid", "devices": "udid"]
        where args["family"] == "all" || args["family"].text == family {
            let field = key == "serialNumber" ? "serialFingerprint" : key + "Fingerprint"
            result[family] = .array(
                inventory[family].array.filter { selected.isEmpty || selected.contains($0.id) }.map { item in
                    found.insert(item.id)
                    return item.excluding([key, "publicKeyFingerprint"]).adding([
                        field: Payload(Data(item[key].text.utf8).sha256)
                    ])
                })
        }
        guard selected.isSubset(of: found) else {
            throw ServerError(
                "resourceNotFound",
                "One or more selected provisioning resources were not found in the requested family.")
        }
        return result
    }
    /// Download only one exact, canonical artifact to an exclusive mode-0600 file.
    func artifact(_ args: Payload, _ roots: [String]) async throws -> Payload {
        let path = try PrivateFiles.destination(args["destination"].text, roots: roots, canonical: true)
        let family = args["family"].text
        let field = family + "Content"
        let item = try await one("/v1/\(family)s/" + args.id, family + "s", [field])
        guard item.id == args.id, let value = item.attributes[field].string, let data = Data(base64Encoded: value),
            data.base64EncodedString() == value
        else { throw ServerError("artifactUnavailable", "Requested signing artifact is unavailable.") }
        if family == "certificate" {
            _ = try SigningMaterial.certificate(data)
        } else if !SigningMaterial.envelope(data) {
            throw ServerError("invalidArtifact", "Downloaded provisioning profile is not a complete DER CMS envelope.")
        }
        try Task.checkCancellation()
        try PrivateFiles.write(
            data, directory: (path as NSString).deletingLastPathComponent, name: (path as NSString).lastPathComponent)
        return [
            "path": Payload(path), "type": args["family"], "size": Payload(data.count), "sha256": Payload(data.sha256),
        ]
    }
}
