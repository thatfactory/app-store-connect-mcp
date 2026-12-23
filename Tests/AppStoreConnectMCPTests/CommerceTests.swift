import Foundation
import HTTPTypes
import HTTPTypesFoundation
import Testing

@testable import AppStoreConnectMCP

/// Verify the commerce contract with an isolated repository and a paginated synthetic price catalog.
final class CommerceTests {
    private let fixture: Fixture
    private let service: Service
    private let catalog = Market()
    private let free: Payload = ["price": ["mode": "free", "baseTerritory": "USA"]]
    private let all: Payload = ["availability": ["territories": "all", "availableInNewTerritories": true]]

    /// Use one exact app and account per test. Every API call goes through the simulated market.
    init() throws {
        fixture = try Fixture()
        try fixture.put(
            "app.json",
            [
                "schemaVersion": 1, "app": ["appStoreId": "123", "bundleId": "com.test.app", "primaryLocale": "en-US"],
                "platforms": ["MAC_OS"], "localizations": ["en-US"],
            ])
        let config = try Configuration(
            ["--allowed-root", fixture.parent.path, "--allow-writes"], environment: fixture.environment)
        service = Service(
            config: config, catalog: fixture.catalog, send: { [catalog] in try await catalog.send($0, $1) })
    }

    /// Keep exact prices as decimal strings without exponent, sign or binary coercion.
    @Test func exactDecimals() throws {
        #expect(try ASCClient.decimal("000.000") == "0")
        #expect(try ASCClient.decimal("12345678901234567890.1200") == "12345678901234567890.12")
        for value in ["NaN", "-1", "1e3", "0x01", ".5"] {
            #expect(throws: ServerError.self) { try ASCClient.decimal(value) }
        }
    }

    /// A missing commerce document leaves an existing paid listing unmanaged.
    @Test func unmanagedListing() async throws {
        await catalog.configure(.paid)
        #expect(try await plan()["noOp"] == true)
        #expect(await catalog.writes.isEmpty)
    }

    /// Show all current territories and persist the same summary for host review.
    @Test func matchingListing() async throws {
        let proposal = try await plan(free.adding(all))
        #expect(proposal["noOp"] == true)
        let comparison = proposal["summary"]["availabilityComparison"]
        #expect(comparison["manualActionRequired"] == false)
        #expect(comparison["requestedTerritories"] == ["DEU", "USA"])
        #expect(await catalog.visitedSecondPage)
        let bytes = try Data(contentsOf: URL(fileURLWithPath: proposal["planPath"].text))
        #expect(try Payload.parse(bytes)["summary"] == proposal["summary"])
    }

    /// Require one approved app-wide price change, then reconcile a dropped response by readback.
    @Test func reconcileFreePrice() async throws {
        await catalog.configure(.paid, .lost)
        let proposal = try await plan(free)
        #expect(proposal["operations"].array.count == 1)
        let operation = try #require(proposal["operations"].array.first)
        #expect(operation["scope"].text.contains("APP-WIDE"))
        let result = try await apply(proposal)
        #expect(result["state"] == "complete")
        #expect(result["operations"].array.first?["state"] == "reconciled")
        let writes = await catalog.writes
        #expect(writes.count == 1)
        let body = try #require(writes.first)
        let price = try #require(body["included"].array.first)
        #expect(price["relationships"]["appPricePoint"]["data"].id == "ZERO")
        #expect(price.id == "$" + "{newprice-0}")
        #expect(price.id == body["data"]["relationships"]["manualPrices"]["data"].array.first?.id)
        #expect(price.attributes.has("startDate"))
        #expect(price.attributes["startDate"] == .null)
        #expect(try await plan()["noOp"] == true)
    }

    /// Match only an exact, unique paid or free point.
    @Test func selectPricePoint() async throws {
        let result = try await apply(plan(paid("1.99")))
        #expect(result["state"] == "complete")
        await expectCode("ambiguousPrice") { try await plan(paid("1.98")) }
        await catalog.configure(.paid, .duplicate)
        await expectCode("ambiguousPrice") { try await plan(free) }
        #expect(await catalog.writes.count == 1)
    }

    /// Preserve existing future schedules and per-territory overrides.
    @Test func complexSchedule() async {
        await catalog.configure(.paid, .future)
        await expectCode("complexPriceSchedule") { try await plan(free) }
        await catalog.configure(.paid, .override)
        await expectCode("complexPriceSchedule") { try await plan(free) }
        #expect(await catalog.writes.isEmpty)
    }

    /// Availability changes are advisory even when the host approves all operations.
    @Test func manualAvailability() async throws {
        await catalog.configure(.restricted)
        let proposal = try await plan(all)
        #expect(proposal["noOp"] == true)
        let comparison = proposal["summary"]["availabilityComparison"]
        #expect(comparison["manualActionRequired"] == true)
        #expect(comparison["additions"] == ["DEU"])
        #expect(try await apply(proposal)["state"] == "complete")
        let selected = try await plan(["availability": ["territories": ["DEU"]]])
        #expect(selected["summary"]["availabilityComparison"]["removals"] == ["USA"])
        #expect(await catalog.writes.isEmpty)
    }

    /// A changed schedule invalidates approval, and provider denial stays a failed operation.
    @Test func staleAndForbidden() async throws {
        let proposal = try await plan(paid("1.99"))
        await catalog.configure(.future)
        await expectCode("stalePlan") { try await apply(proposal) }
        #expect(await catalog.writes.isEmpty)
        await catalog.configure(.forbidden)
        let result = try await apply(plan())
        #expect(result["state"] == "partial")
        #expect(result["operations"].array.first?["state"] == "failed")
        #expect(result["operations"].array.first?["code"] == "permissionDenied")
        #expect(try !result.serialized().contains("private-provider-detail"))
        #expect(await catalog.writes.count == 1)
    }

    /// Reject territories outside the catalog and points for another app.
    @Test func invalidCatalog() async {
        await expectCode("unknownTerritory") { try await plan(["availability": ["territories": ["XXX"]]]) }
        await catalog.configure(.wrongParent)
        await expectCode("wrongParent") { try await plan(free) }
        #expect(await catalog.writes.isEmpty)
    }

    /// A future automatic price makes readback ambiguous. Polling must never replay the POST.
    @Test func ambiguousReadback() async throws {
        await catalog.configure(.paid, .lost, .automatic)
        let proposal = try await plan(free)
        let result = try await apply(proposal)
        #expect(result["state"] == "partial")
        #expect(result["operations"].array.first?["state"] == "outcomeUnknown")
        let status = try await service.call("get_operation_status", ["planId": proposal["planId"], "poll": true])
        #expect(status["operations"].array.first?["state"] == "outcomeUnknown")
        #expect(await catalog.writes.count == 1)
    }

    // MARK: - Private

    /// Construct a manifest for one exact base price.
    private func paid(_ amount: String) -> Payload {
        ["price": ["mode": "paid", "baseTerritory": "USA", "customerPrice": Payload(amount)]]
    }

    /// Optionally replace local intent and return both requested domains.
    private func plan(_ manifest: Payload? = nil) async throws -> Payload {
        if let manifest { try fixture.put("commerce.json", manifest.adding(["schemaVersion": 1])) }
        return try await service.call(
            "plan_commerce_changes", fixture.selection.adding(["domains": ["price", "availability"]]))
    }

    /// Authorize exactly the operations returned for the approved proposal.
    private func apply(_ proposal: Payload) async throws -> Payload {
        try await service.call("apply_plan", proposal.approval)
    }

    /// Model independent schedule conditions and the outcome of an approved write.
    private actor Market {
        /// Every scenario starts with a free, unrestricted base price.
        enum Condition { case paid, lost, future, override, automatic, duplicate, wrongParent, restricted, forbidden }
        private var conditions: Set<Condition> = []
        private(set) var writes: [Payload] = []
        private(set) var visitedSecondPage = false
        private let schedule: Payload = ["id": "SCHEDULE", "type": "appPriceSchedules"]

        /// Simulate a remote change between tool calls.
        func configure(_ values: Condition...) { conditions = Set(values) }

        /// Record the full compound document and distinguish lost replies from definite denial.
        func send(_ request: HTTPRequest, _ bytes: Data?) throws -> (HTTPResponse, Data) {
            let url = try #require(request.url)
            let path = url.path
            if request.method == .get {
                var response: Payload = ["data": try read(path, query: url.query)]
                if path == "/v1/territories", url.query == nil {
                    response["links"] = ["next": "https://api.appstoreconnect.apple.com/v1/territories?cursor=2"]
                }
                return (.init(status: .ok), try response.encoded())
            }
            #expect(request.method == .post)
            #expect(path == "/v1/appPriceSchedules")
            let document = try Payload.parse(#require(bytes))
            writes.append(document)
            if conditions.contains(.forbidden) {
                let failure: Payload = ["errors": [["code": "FORBIDDEN_ERROR", "detail": "private-provider-detail"]]]
                return (.init(status: .forbidden), try failure.encoded())
            }
            let price = try #require(document["included"].array.first)
            let point = price["relationships"]["appPricePoint"]["data"].id
            #expect(["ZERO", "PAID"].contains(point))
            if point == "ZERO" { conditions.remove(.paid) } else { conditions.insert(.paid) }
            if conditions.contains(.lost) { throw URLError(.networkConnectionLost) }
            let result: Payload = ["data": schedule]
            return (.init(status: .created), try result.encoded())
        }

        /// Serve only the expected app, catalog, schedule and availability reads.
        private func read(_ path: String, query: String?) throws -> Payload {
            switch path {
            case "/v1/apps/123":
                return ["id": "123", "type": "apps", "attributes": ["bundleId": "com.test.app"]]
            case "/v1/territories":
                if query == "cursor=2" {
                    visitedSecondPage = true
                    return [["id": "DEU", "type": "territories", "attributes": ["currency": "EUR"]]]
                }
                return [["id": "USA", "type": "territories", "attributes": ["currency": "USD"]]]
            case "/v1/apps/123/appPriceSchedule": return schedule
            case "/v1/appPriceSchedules/SCHEDULE/baseTerritory": return ["id": "USA", "type": "territories"]
            case "/v1/appPriceSchedules/SCHEDULE/manualPrices":
                var values = [
                    entry("MANUAL", "USA", conditions.contains(.paid) ? "PAID" : "ZERO", conditions.contains(.future))
                ]
                if conditions.contains(.override) { values.append(entry("OVERRIDE", "DEU", "PAID-DEU", false)) }
                return .array(values)
            case "/v1/appPriceSchedules/SCHEDULE/automaticPrices":
                return conditions.contains(.automatic) && !writes.isEmpty
                    ? [entry("AUTO", "DEU", "PAID-DEU", true)] : []
            case "/v3/appPricePoints/ZERO": return point("ZERO", "0.00")
            case "/v3/appPricePoints/PAID": return point("PAID", "1.99")
            case "/v1/apps/123/appPricePoints":
                var points = [point("ZERO", "0.00"), point("PAID", "1.99")]
                if conditions.contains(.duplicate) { points.append(point("ZERO-2", "0.00")) }
                return .array(points)
            case "/v1/apps/123/appAvailabilityV2":
                return [
                    "id": "AVAIL", "type": "appAvailabilities",
                    "attributes": ["availableInNewTerritories": Payload(!conditions.contains(.restricted))],
                ]
            case "/v2/appAvailabilities/AVAIL/territoryAvailabilities":
                return .array(
                    ["USA", "DEU"].map { territory in
                        let available = territory == "USA" || !conditions.contains(.restricted)
                        return [
                            "id": Payload("AVAIL-" + territory), "type": "territoryAvailabilities",
                            "attributes": [
                                "available": Payload(available),
                                "contentStatuses": ["AVAILABLE_FOR_SALE_UNRELEASED_APP"],
                            ],
                            "relationships": ["territory": .link("territories", territory)],
                        ]
                    })
            default:
                Issue.record("Unexpected route \(path)")
                throw URLError(.unsupportedURL)
            }
        }

        /// Link a schedule row to its territory and exact catalog point.
        private func entry(_ id: String, _ territory: String, _ point: String, _ future: Bool) -> Payload {
            [
                "id": Payload(id), "type": "appPrices",
                "attributes": ["startDate": future ? "2999-01-01" : .null, "endDate": .null],
                "relationships": [
                    "territory": .link("territories", territory), "appPricePoint": .link("appPricePoints", point),
                ],
            ]
        }

        /// Return the provider's string-valued amount and both parent relationships.
        private func point(_ id: String, _ price: String) -> Payload {
            [
                "id": Payload(id), "type": "appPricePoints", "attributes": ["customerPrice": Payload(price)],
                "relationships": [
                    "territory": .link("territories", "USA"),
                    "app": .link("apps", conditions.contains(.wrongParent) ? "999" : "123"),
                ],
            ]
        }
    }
}
