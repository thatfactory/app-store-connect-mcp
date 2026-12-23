import Foundation
import HTTPTypes

/// Exact App Store price point selection and read-only territory comparisons.
extension ASCClient {
    /// Compare nonnegative decimal strings without floating point conversion.
    static func decimal(_ raw: String) throws -> String {
        guard raw.count <= 40, raw.matches(#"^[0-9]+(?:\.[0-9]+)?$"#) else {
            throw ServerError("invalidPrice", "Prices must be exact nonnegative decimal strings.")
        }
        let parts = raw.components(separatedBy: ".")
        var whole = parts[0]
        var fraction = parts.count > 1 ? parts[1] : ""
        while whole.count > 1 && whole.first == "0" { whole.removeFirst() }
        while fraction.last == "0" { fraction.removeLast() }
        return whole + (fraction.isEmpty ? "" : "." + fraction)
    }
    /// Check price point parent identity before comparing a customer price.
    func point(_ item: Payload, _ territory: String, _ app: String) throws -> Payload {
        let price = try Self.resource(item, "appPricePoints", ["customerPrice"])
        guard try item.relation("app", "apps") == app, try item.relation("territory", "territories") == territory else {
            throw ServerError("wrongParent", "Price point belongs to another app or territory.")
        }
        return [
            "pointId": price["id"], "customerPrice": Payload(try Self.decimal(price.attributes["customerPrice"].text)),
        ]
    }
    /// Read current and future schedule entries without dropping overrides.
    func prices(_ identifier: String, _ family: String) async throws -> Payload {
        let items = try await list(
            "/v1/appPriceSchedules/\(identifier)/\(family)Prices?include=appPricePoint,territory")
        guard items.count <= 1000 else {
            throw ServerError("complexPriceSchedule", "Price schedule exceeds the supported read budget.")
        }
        var ids = Set<String>()
        let records = try items.map { item -> Payload in
            let price = try Self.resource(item, "appPrices", ["startDate", "endDate"])
            guard ids.insert(price.id).inserted,
                price.attributes.object.values.allSatisfy({ $0 == .null || $0.text.matches(#"^\d{4}-\d{2}-\d{2}$"#) })
            else { throw ServerError("invalidPriceSchedule", "Duplicate price schedule entry or invalid date.") }
            return [
                "id": price["id"], "territory": Payload(try item.relation("territory", "territories")),
                "pointId": Payload(try item.relation("appPricePoint", "appPricePoints")),
                "startDate": price.attributes["startDate"], "endDate": price.attributes["endDate"],
            ]
        }
        return .array(records.sorted { $0.id < $1.id })
    }
    /// Refuse ambiguous active price schedules.
    func schedule(_ app: String) async throws -> Payload {
        let current = try await optional("/v1/apps/\(app)/appPriceSchedule")
        if current == .null { return .null }
        let item = try Self.resource(current, "appPriceSchedules")
        let base = try await one("/v1/appPriceSchedules/\(item.id)/baseTerritory", "territories").id
        let manual = try await prices(item.id, "manual")
        let automatic = try await prices(item.id, "automatic")
        let today = String(Date().ISO8601Format().prefix(10))
        let active = manual.array.filter {
            $0["territory"].text == base && $0["startDate"].text <= today
                && ($0["endDate"] == .null || $0["endDate"].text > today)
        }
        guard active.count <= 1 else {
            throw ServerError("ambiguousPriceSchedule", "Multiple active base prices require manual inspection.")
        }
        var price: Payload = .null
        if let identifier = active.first?["pointId"].text {
            price = try await point(
                request("/v3/appPricePoints/" + identifier + "?include=territory,app")["data"], base, app)
            guard price["pointId"].text == identifier else {
                throw ServerError("invalidPrice", "Current point could not be verified.")
            }
        }
        return [
            "id": item["id"], "baseTerritory": Payload(base), "manual": manual, "automatic": automatic,
            "current": price,
        ]
    }
    /// Observe configured availability without calling pre-order-specific mutation routes.
    func availability(_ app: String, _ territories: [String]) async throws -> Payload {
        let raw = try await optional("/v1/apps/\(app)/appAvailabilityV2")
        if raw == .null { return .null }
        let item = try Self.resource(raw, "appAvailabilities", ["availableInNewTerritories"])
        let incomplete = ServerError("incompleteSnapshot", "Territory availability fields are incomplete.")
        guard item.attributes["availableInNewTerritories"].isBool else { throw incomplete }
        var ids = Set<String>()
        var seen = Set<String>()
        let entries = try await list("/v2/appAvailabilities/\(item.id)/territoryAvailabilities?include=territory").map {
            raw -> Payload in
            let entry = try Self.resource(raw, "territoryAvailabilities", ["available"])
            let territory = try raw.relation("territory", "territories")
            let statuses = raw.attributes["contentStatuses"]
            guard territories.contains(territory), entry.attributes["available"].isBool, statuses.isArray,
                statuses.array.allSatisfy({ $0.text.matches("^[A-Z_]{1,100}$") }), ids.insert(entry.id).inserted,
                seen.insert(territory).inserted
            else { throw incomplete }
            return [
                "id": entry["id"], "territory": Payload(territory), "available": entry.attributes["available"],
                "contentStatuses": statuses,
            ]
        }
        return item.flattened.adding([
            "territories": .array(entries.sorted { $0["territory"].text < $1["territory"].text })
        ])
    }
}

extension Service {
    /// Capture account-wide price and availability state for explicitly requested domains.
    func commerce(_ args: Payload, _ proposing: Bool) async throws -> Snapshot {
        let scopes = args["domains"].strings
        guard Set(scopes).count == scopes.count else {
            throw ServerError("invalidSelection", "Select each commerce domain once.")
        }
        let local = try Repository(["root": args["root"], "domains": ["commerce"]], config: config, catalog: catalog)
        try local.requireValid()
        let manifest = local.desired["commerce.json"].only(scopes)
        let app = try await api.verifiedApp(local.app["app"])
        let territories = try await api.many("/v1/territories", "territories", ["currency"]).map(\.flattened).sorted {
            $0.id < $1.id
        }
        guard !territories.isEmpty,
            territories.allSatisfy({ $0.id.matches("^[A-Z]{3}$") && $0["currency"].text.matches("^[A-Z]{3}$") })
        else { throw ServerError("invalidTerritory", "Territory catalog must supply exact IDs and currencies.") }
        let target: Payload = [
            "appId": app["id"], "bundleId": app.attributes["bundleId"], "scope": "app-wide commerce",
        ]
        var snapshot = try await Snapshot("commerce", local, api.authorization.credentials().identity, target)
        var remote: Payload = ["app": app.flattened.only(["id", "bundleId"]), "territories": .array(territories)]
        let unknown = ServerError("unknownTerritory", "Use exact current territory catalog IDs.")
        if scopes.contains("price") {
            remote["price"] = try await api.schedule(app.id)
            if manifest.has("price") {
                let intent = manifest["price"]
                let base = intent["baseTerritory"].text
                guard let territory = territories.first(where: { $0.id == base }) else { throw unknown }
                let amount = try intent["mode"] == "free" ? "0" : ASCClient.decimal(intent["customerPrice"].text)
                if intent["mode"] == "paid" && amount == "0" {
                    throw ServerError("invalidPrice", "Use free mode for a zero price.")
                }
                let query = ASCClient.query([("filter[territory]", base), ("include", "territory,app")])
                let points = try await api.list("/v1/apps/\(app.id)/appPricePoints" + query).map {
                    try api.point($0, base, app.id)
                }
                let matches = points.filter { $0["customerPrice"].text == amount }
                guard Set(points.map { $0["pointId"].text }).count == points.count, matches.count == 1,
                    let point = matches.first
                else { throw ServerError("ambiguousPrice", "Exactly one catalog point must match the desired amount.") }
                remote["desiredPrice"] = point.adding([
                    "baseTerritory": Payload(base), "currency": territory["currency"],
                ])
            }
        }
        var comparison: Payload = .null
        if scopes.contains("availability") {
            let ids = territories.map(\.id)
            let actual = try await api.availability(app.id, ids)
            remote["availability"] = actual
            if manifest.has("availability") {
                let intent = manifest["availability"]
                let request = intent["territories"]
                let requested = request == "all" ? ids : request.strings.sorted()
                guard Set(requested).isSubset(of: ids) else { throw unknown }
                remote["desiredAvailability"] = intent.adding(["territories": Payload(requested)])
                let configured = actual["territories"].array.filter { $0["available"].enabled }.map {
                    $0["territory"].text
                }
                let additions = requested.filter { !configured.contains($0) }
                let removals = configured.filter { !requested.contains($0) }
                let unreported = requested.filter { territory in
                    !actual["territories"].array.contains(where: { $0["territory"].text == territory })
                }
                let future =
                    intent.has("availableInNewTerritories")
                    && intent["availableInNewTerritories"] != actual["availableInNewTerritories"]
                comparison = [
                    "requestedTerritories": Payload(requested), "additions": Payload(additions),
                    "removals": Payload(removals), "unreportedTerritories": Payload(unreported),
                    "manualActionRequired": Payload(!additions.isEmpty || !removals.isEmpty || future),
                    "explanation":
                        "Generic availability writes are disabled. Review differences in App Store Connect. Configured availability does not prove effective distribution or fulfill owner obligations.",
                ]
                if intent.has("availableInNewTerritories") {
                    comparison["requestedFutureTerritories"] = intent["availableInNewTerritories"]
                }
            }
        }
        let before = remote["price"]
        let desired = remote["desiredPrice"]
        snapshot.remote = remote
        snapshot.summary = [
            "scope": "app-wide", "price": before, "desiredPrice": desired, "availability": remote["availability"],
            "availabilityComparison": comparison,
        ]
        guard proposing, desired != .null,
            before["baseTerritory"] != desired["baseTerritory"]
                || before["current"]["customerPrice"] != desired["customerPrice"]
        else { return snapshot }
        if before != .null && !Self.simple(before) {
            throw ServerError(
                "complexPriceSchedule", "Existing overrides or future schedules require manual preservation.")
        }
        let after = desired.adding([
            "start": "immediate", "affectedTerritories": remote["territories"],
            "scheduleImpact": "Replaces the simple current base schedule; no future scheduling supported.",
        ])
        snapshot.changes.append(
            Change(
                "commerce", "price", before, after,
                scope: "APP-WIDE; immediate base price replacement and Apple-generated territorial equalization",
                identifier: Change.identifier("commerce", app.id + ":price"),
                verify: { state in
                    let price = state["price"]
                    return Self.simple(price) && price["baseTerritory"] == desired["baseTerritory"]
                        && price["current"] == desired.only(["pointId", "customerPrice"])
                }, receipt: { state in [state["price"].id] + state["price"]["manual"].array.map(\.id) }
            ) { _ in
                let identifier = "$" + "{newprice-0}"
                let relationships: Payload = [
                    "app": .link("apps", app.id), "baseTerritory": .link("territories", desired["baseTerritory"].text),
                    "manualPrices": ["data": [["type": "appPrices", "id": Payload(identifier)]]],
                ]
                let price: Payload = [
                    "type": "appPrices", "id": Payload(identifier),
                    "attributes": ["startDate": .null, "endDate": .null],
                    "relationships": ["appPricePoint": .link("appPricePoints", desired["pointId"].text)],
                ]
                try await api.request(
                    "/v1/appPriceSchedules", .post,
                    ["data": ["type": "appPriceSchedules", "relationships": relationships], "included": [price]])
            })
        return snapshot
    }
    /// A replacement must not discard future scheduling or territorial overrides.
    private static func simple(_ price: Payload) -> Bool {
        let manual = price["manual"].array
        let today = String(Date().ISO8601Format().prefix(10))
        return manual.count == 1 && manual.first?["territory"] == price["baseTerritory"]
            && (manual + price["automatic"].array).allSatisfy {
                $0["endDate"] == .null && $0["startDate"].text <= today
            }
    }
}
