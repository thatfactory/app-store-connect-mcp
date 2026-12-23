import Foundation
import HTTPTypes
import Synchronization

/// Plan one explicitly managed desktop screenshot set, preserving merge extras and order.
struct ScreenPlan: Sendable {
    let locale: String
    let localeID: String
    let root: String
    let roots: [String]
    let api: ASCClient
    let transfer: @Sendable (StoragePart, Data) async throws -> Void
    var key: String { "set:" + locale }
    var scope: String { locale + "/APP_DESKTOP" }
    /// Keep stable identities for each discrete operation.
    func identity(_ tag: String) -> String { Change.identifier("screenshot", locale + ":" + tag) }
    /// Match Apple's completed source checksum and size, independently of the visible filename.
    static func matches(_ item: Payload, _ source: Payload) -> Bool {
        item["state"] == "COMPLETE" && item["md5"] == source["md5"] && item["size"] == source["size"]
    }
    /// Require exact current membership before submitting the approved order.
    static func order(_ targets: [Payload], _ images: [Payload]) throws -> [String] {
        let result = try targets.map { target in
            let candidates = images.filter { target.has("id") ? $0.id == target.id : matches($0, target) }
            guard candidates.count == 1, let item = candidates.first else {
                throw ServerError(
                    "screenshotEquivalenceUnknown", "Retained or uploaded screenshot identity is not uniquely verified."
                )
            }
            return item.id
        }
        guard result.count == images.count, Set(result).count == result.count else {
            throw ServerError("stalePlan", "Membership changed before reordering.")
        }
        return result
    }
    /// Compute dependencies so destructive removals occur early only when capacity demands it.
    func changes(_ set: Payload, _ sources: [Payload], _ replace: Bool) throws -> [Change] {
        let current = set["images"].array
        guard Set(sources.map { $0["md5"].text }).count == sources.count else {
            throw ServerError("duplicateScreenshotBytes", "Do not repeat identical source bytes under different paths.")
        }
        var targets: [Payload] = []
        var missing: [Payload] = []
        var items: [Change] = []
        for source in sources {
            let matches = current.filter { Self.matches($0, source) }
            guard matches.count <= 1 else {
                throw ServerError("ambiguousScreenshot", "Multiple screenshots match these bytes.")
            }
            if let item = matches.first {
                targets.append(item.only(["id"]))
            } else {
                targets.append(source)
                missing.append(source)
            }
        }
        let extra = current.filter { !targets.map(\.id).contains($0.id) }
        if !replace {
            guard extra.allSatisfy({ $0["state"] == "COMPLETE" && $0["md5"] != .null }) else {
                throw ServerError("screenshotEquivalenceUnknown", "Resolve pending uploads before merging.")
            }
            targets += extra.map { $0.only(["id"]) }
        }
        guard targets.count <= 10 else { throw ServerError("setFull", "The complete order exceeds ten screenshots.") }
        if set == .null && !sources.isEmpty {
            items.append(
                change("set", "create", .null, ["localeId": Payload(localeID), "display": "APP_DESKTOP"], [], .null))
        }
        let removals = replace ? extra : []
        let early = max(0, current.count + missing.count - 10)
        func remove(_ image: Payload, _ gap: Bool) {
            items.append(
                change(
                    "delete:" + image.id, "remove", image,
                    [
                        "removed": true, "temporaryGap": Payload(gap),
                        "restoration": "Requires original bytes; no rollback is available.",
                    ], items.map(\.id), set["id"]))
        }
        for item in removals.prefix(early) { remove(item, true) }
        for source in missing {
            items.append(change("upload:" + source["sha256"].text, "create", .null, source, items.map(\.id), set["id"]))
        }
        for item in removals.dropFirst(early) { remove(item, false) }
        if !items.isEmpty || current.map(\.id) != targets.map(\.id) {
            items.append(
                change("order", "update", Payload(current.map(\.id)), .array(targets), items.map(\.id), set["id"]))
        }
        return items
    }
    /// Retain the immediate pre-dispatch set and random upload marker for read-only reconciliation.
    private func change(
        _ tag: String, _ kind: String, _ before: Payload, _ after: Payload, _ dependencies: [String], _ parent: Payload
    ) -> Change {
        let prior = Mutex<Payload>(.null)
        let session = UUID().uuidString.lowercased()
        let filename = "mcp-" + session + "-" + (after["path"].text as NSString).lastPathComponent
        return Change(
            "screenshots", key, before, after, scope: scope, kind: kind, identifier: identity(tag),
            dependencies: dependencies, payload: Payload(tag),
            verify: { state in
                let set = state[key]
                let existing = prior.withLock { $0 }
                let images = set["images"].array
                let original = existing["images"].array
                guard set["localeId"].text == localeID else { return false }
                if tag == "set" { return images.isEmpty }
                guard existing.id == set.id else { return false }
                if tag.hasPrefix("delete:") { return images == original.filter { $0.id != before.id } }
                if tag.hasPrefix("upload:") {
                    let added = images.filter { $0["name"].text == filename && Self.matches($0, after) }
                    return added.count == 1 && images.filter { $0.id != added.first?.id } == original
                }
                guard let expected = try? Self.order(after.array, images) else { return false }
                return expected == images.map(\.id) && images.count == original.count
                    && images.allSatisfy { $0["state"] == "COMPLETE" && original.contains($0) }
            }, receipt: { state in [state[key].id] + state[key]["images"].array.map(\.id) },
            dispatch: { state in
                let set = state[key]
                prior.withLock { $0 = set }
                let stale = ServerError("stalePlan", "Approved screenshot membership changed.")
                if tag == "set" {
                    guard set == .null else { throw stale }
                    try await api.request(
                        "/v1/appScreenshotSets", .post,
                        [
                            "data": [
                                "type": "appScreenshotSets", "attributes": ["screenshotDisplayType": "APP_DESKTOP"],
                                "relationships": [
                                    "appStoreVersionLocalization": .link("appStoreVersionLocalizations", localeID)
                                ],
                            ]
                        ])
                    return
                }
                guard !set.id.isEmpty, parent == .null || set["id"] == parent else { throw stale }
                if tag.hasPrefix("delete:") {
                    guard set["images"].array.contains(before) else { throw stale }
                    try await api.request("/v1/appScreenshots/" + before.id, .delete)
                } else if tag.hasPrefix("upload:") {
                    guard !set["images"].array.contains(where: { Self.matches($0, after) }) else { throw stale }
                    _ = try await Upload(
                        root: root, roots: roots, api: api, image: after, setID: set.id, transfer: transfer
                    ).start(session)
                } else {
                    let ids = try Self.order(after.array, set["images"].array)
                    try await api.request(
                        "/v1/appScreenshotSets/\(set.id)/relationships/appScreenshots", .patch,
                        ["data": .array(ids.map { ["type": "appScreenshots", "id": Payload($0)] })])
                }
            })
    }
}

extension Service {
    /// Capture exact locale, set, ordered membership and checksum evidence.
    func screenshots(_ args: Payload, _ proposing: Bool) async throws -> Snapshot {
        let locales = args["locales"].strings
        guard Set(locales).count == locales.count else {
            throw ServerError("invalidSelection", "Select each locale once.")
        }
        let local = try Repository(args.adding(["domains": ["screenshots"]]), config: config, catalog: catalog)
        try local.requireValid()
        let app = try await api.verifiedApp(local.app["app"])
        let matches = try await api.many(
            "/v1/apps/\(app.id)/appStoreVersions", "appStoreVersions", ASCClient.versionFields
        ).filter { $0.attributes["platform"] == "MAC_OS" && $0.attributes["versionString"] == args["version"] }
        guard matches.count == 1, let version = matches.first else {
            throw ServerError("versionNotFound", "Select one exact existing macOS version.")
        }
        guard ASCClient.editableVersion.contains(version.state) else {
            throw ServerError("noneditableVersion", "Screenshot sync requires a supported editable version.")
        }
        let languages = try await api.many(
            "/v1/appStoreVersions/\(version.id)/appStoreVersionLocalizations", "appStoreVersionLocalizations",
            ["locale"])
        let target: Payload = [
            "appId": app["id"], "bundleId": app.attributes["bundleId"], "platform": "MAC_OS",
            "version": args["version"],
        ]
        var snapshot = try await Snapshot("screenshots", local, api.authorization.credentials().identity, target)
        snapshot.remote = [
            "app": app.flattened.only(["id", "bundleId"]),
            "version": ["id": version["id"], "state": Payload(version.state)],
            "locales": .array(languages.map(\.flattened).sorted { $0.id < $1.id }),
        ]
        var seen = Set<String>()
        var images = Set<String>()
        for locale in locales {
            let manifest = local.desired[local.prefix + "/localizations/" + locale + "/screenshots.json"]
            guard manifest["sets"].has("APP_DESKTOP") else { continue }
            let candidates = languages.filter { $0.attributes["locale"].text == locale }
            guard candidates.count == 1, let language = candidates.first else {
                throw ServerError(
                    "localizationRequired", "Create each selected version localization before synchronization.")
            }
            let sets = try await api.many(
                "/v1/appStoreVersionLocalizations/\(language.id)/appScreenshotSets", "appScreenshotSets",
                ["screenshotDisplayType"]
            ).filter { $0.attributes["screenshotDisplayType"] == "APP_DESKTOP" }
            guard sets.count <= 1 else {
                throw ServerError("ambiguousScreenshotSet", "Multiple APP_DESKTOP sets exist.")
            }
            let plan = ScreenPlan(
                locale: locale, localeID: language.id, root: local.files.root, roots: config.roots, api: api,
                transfer: transfer)
            snapshot.remote["locale:" + locale] = language["id"]
            snapshot.remote[plan.key] = .null
            if let set = sets.first {
                guard seen.insert(set.id).inserted else {
                    throw ServerError("wrongParent", "A set is shared across multiple localizations.")
                }
                let listed = try await api.list(
                    "/v1/appScreenshotSets/\(set.id)/appScreenshots?include=appScreenshotSet")
                let order = try await api.many(
                    "/v1/appScreenshotSets/\(set.id)/relationships/appScreenshots", "appScreenshots"
                ).map(\.id)
                guard listed.count <= 10, order.count == listed.count else {
                    throw ServerError(
                        "incompleteSnapshot", "Screenshot membership is incomplete or exceeds ten entries.")
                }
                let ordered = try order.map { identifier -> Payload in
                    guard let item = listed.first(where: { $0.id == identifier }), images.insert(identifier).inserted
                    else { throw ServerError("wrongParent", "Screenshot membership is missing or repeated.") }
                    let raw = try ASCClient.resource(
                        item, "appScreenshots", ["fileName", "fileSize", "sourceFileChecksum"])
                    if let parent = item["relationships"]["appScreenshotSet"]["data"]["id"].string, parent != set.id {
                        throw ServerError("wrongParent", "Parent contradicts destination set.")
                    }
                    let state = item.attributes["assetDeliveryState"]["state"]
                    guard ["AWAITING_UPLOAD", "UPLOAD_COMPLETE", "COMPLETE", "FAILED"].contains(state.text),
                        raw.attributes["fileName"].string != nil, raw.attributes["fileSize"].integer != nil
                    else {
                        throw ServerError(
                            "incompleteSnapshot", "Screenshot identity and processing state are required.")
                    }
                    let checksum = raw.attributes["sourceFileChecksum"]
                    guard checksum == .null || checksum.text.matches("^[0-9a-fA-F]{32}$") else {
                        throw ServerError("invalidChecksum", "Expected a documented MD5 checksum.")
                    }
                    return [
                        "id": Payload(identifier), "name": raw.attributes["fileName"],
                        "size": raw.attributes["fileSize"],
                        "md5": checksum == .null ? .null : Payload(checksum.text.lowercased()), "state": state,
                    ]
                }
                snapshot.remote[plan.key] = ["id": set["id"], "localeId": language["id"], "images": .array(ordered)]
            }
            if proposing {
                let sources = manifest["sets"]["APP_DESKTOP"].strings.map {
                    local.images[$0].only(["sha256", "md5", "size"]).adding(["path": Payload($0)])
                }
                snapshot.changes += try plan.changes(snapshot.remote[plan.key], sources, manifest["mode"] == "replace")
            }
        }
        return snapshot
    }
}
