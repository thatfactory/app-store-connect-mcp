import Foundation

extension Service {
    /// Materialize a fresh checkout without overwriting prior files, copying reviewer details or claiming screenshot originals.
    func export(_ state: Payload, to destination: String) throws -> Payload {
        guard state.has("version"), state.has("appInfo") else {
            throw ServerError(
                "incompleteSnapshot", "Select an exact version and resolve app information before export.")
        }
        let version = state["version"].attributes
        let app = state["app"]
        let unsupported = ServerError(
            "unsupportedExport", "Remote app/version values cannot be represented losslessly by schema v1.")
        guard let directory = Repository.platforms.first(where: { $0.value == version["platform"].text })?.key else {
            throw unsupported
        }
        let infos = state["appInfoLocalizations"].array
        let localizations = state["versionLocalizations"].array
        var coverage = Set((infos + localizations).map { $0.attributes["locale"].text }).sorted()
        let primary = app.attributes["primaryLocale"].text
        if !coverage.contains(primary) { coverage.append(primary) }
        guard Set(coverage).isSubset(of: ["en-US", "de-DE", "fr-FR", "ja", "pt-BR"]) else {
            throw ServerError(
                "unsupportedLocale",
                "Export requires a supported canonical locale registry; no locale was silently dropped.")
        }
        let manifest: Payload = [
            "schemaVersion": 1,
            "app": app.attributes.only(["bundleId", "primaryLocale", "sku"]).adding(["appStoreId": app["id"]]),
            "platforms": [version["platform"]], "localizations": Payload(coverage),
        ]
        let release = version.only(["platform", "versionString", "copyright", "releaseType"]).adding([
            "schemaVersion": 1
        ])
        guard Catalog.valid(manifest, catalog.schemas["app"] ?? .null),
            Catalog.valid(release, catalog.schemas["version"] ?? .null)
        else { throw unsupported }
        let prefix = "versions/" + directory + "/" + version["versionString"].text
        var content: [String: Data] = [:]
        var unmanaged: [String] = []
        func json(_ path: String, _ value: Payload) throws {
            guard content[path] == nil else { throw ServerError("ambiguousLocale", "Duplicate locale records.") }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            content[path] = try encoder.encode(value) + Data([10])
        }
        try json("app.json", manifest)
        try json(prefix + "/version.json", release)
        for info in infos {
            try json(
                "info/" + info.attributes["locale"].text + ".json",
                info.attributes.only(["name", "subtitle", "privacyPolicyUrl"]))
        }
        for item in localizations {
            let locale = item.attributes["locale"].text
            let local = prefix + "/localizations/" + item.attributes["locale"].text + "/"
            try json(local + "metadata.json", item.attributes.only(["supportUrl", "marketingUrl"]))
            for (field, file) in Repository.textFiles where item.attributes.has(field) {
                if item.attributes[field] == .null {
                    unmanaged.append(locale + ":" + field)
                    continue
                }
                guard let value = item.attributes[field].string else { throw unsupported }
                content[local + file] = Data((value.replacingOccurrences(of: "\r\n", with: "\n") + "\n").utf8)
            }
        }
        if state.has("review") {
            var review = state["review"].only(["demoAccountRequired"])
            for (key, name) in Repository.reviewNames where state["review"]["presentFields"].strings.contains(key) {
                review[key] = ["env": Payload(name)]
            }
            try json(prefix + "/review.json", review)
        }
        func english(_ values: [Payload]) -> Payload {
            .array(values.filter { $0.attributes["locale"] == "en-US" }.map(\.attributes))
        }
        func ids(_ values: [Payload]) -> Payload {
            .array(values.map { ["id": $0["id"], "locale": $0.attributes["locale"]] })
        }
        let baseline: Payload = ["info": english(infos), "version": english(localizations)]
        let fingerprint = try Payload(baseline.encoded().sha256)
        try json(
            "export-inventory.json",
            [
                "schemaVersion": 1, "appId": app["id"], "appInfoId": state["appInfo"]["id"],
                "versionId": state["version"]["id"], "credentialContext": state["credentialContext"],
                "snapshotFingerprint": state["fingerprint"], "englishFingerprint": fingerprint,
                "localizations": ["appInfo": ids(infos), "version": ids(localizations)],
                "screenshots": state["screenshotSets"], "unavailable": state["unavailable"],
                "unmanagedNullTextFields": Payload(unmanaged.sorted()),
                "reviewNotes": "Not exported: owner review required to avoid exposing private information.",
                "screenshotOriginals": "Inventory only; provide original local bytes separately.",
            ])
        let target = try PrivateFiles.destination(destination, roots: config.roots)
        try Task.checkCancellation()
        try PrivateFiles.directory(target, fresh: true)
        for (path, data) in content {
            try Task.checkCancellation()
            guard RepositoryFiles.safe(path) else { throw PrivateFiles.unsafe }
            var parent = target
            for component in path.components(separatedBy: "/").dropLast() {
                parent += "/" + component
                try PrivateFiles.directory(parent)
            }
            try PrivateFiles.write(data, directory: parent, name: (path as NSString).lastPathComponent)
        }
        return [
            "destination": Payload(target), "files": Payload(content.keys.sorted()), "englishFingerprint": fingerprint,
        ]
    }
}
