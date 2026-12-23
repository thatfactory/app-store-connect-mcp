import Foundation
import HTTPTypes
import Testing

@testable import AppStoreConnectMCP

/// Keep app information independent of localized version text and shared fields.
struct LocalizationTests {
    let source: MetadataTests
    let provider: Provider
    let selection: Payload
    let textPath = "/v1/appStoreVersions/VERSION/appStoreVersionLocalizations"

    /// Declare five locales but select only the four missing locale pairs.
    init() async throws {
        source = try await MetadataTests()
        provider = source.fixture.provider
        let additions = ["de-DE", "fr-FR", "pt-BR", "ja"]
        selection = source.fixture.selection.adding([
            "platform": "macOS", "version": "1.0", "locales": Payload(additions),
            "domains": ["appInfo", "versionMetadata"],
        ])
        try source.fixture.put(
            "app.json",
            [
                "schemaVersion": 1, "app": ["appStoreId": "123", "bundleId": "com.test.app", "primaryLocale": "en-US"],
                "categories": ["primary": "UTILITIES"], "platforms": ["MAC_OS"],
                "localizations": Payload(["en-US"] + additions),
            ])
        for locale in additions {
            try source.fixture.put("info/" + locale + ".json", ["name": Payload("Application " + locale)])
            try source.fixture.put(
                source.localPrefix + "localizations/" + locale + "/description.txt", Data("Description\n".utf8))
        }
    }

    /// Populate only empty Apple-initialized companions and preserve omitted English content.
    @Test(arguments: ["empty", "unexpected", "absent"]) func companions(_ mode: String) async throws {
        let localePath = source.infoPath
        await provider.onWrite { [textPath] path, method, data, routes in
            let locale = data.attributes["locale"].text
            var infos = routes[localePath]?.array ?? []
            var texts = routes[textPath]?.array ?? []
            if path == "/v1/appInfoLocalizations" {
                #expect(method == .post && locale != "en-US")
                infos.append(data.adding(["id": Payload("I-" + locale)]))
                if mode != "absent" {
                    texts.append([
                        "id": Payload("T-" + locale), "type": "appStoreVersionLocalizations",
                        "attributes": ["locale": Payload(locale), "description": mode == "empty" ? "" : "Unrelated"],
                    ])
                }
            } else if path == "/v1/appStoreVersionLocalizations" {
                #expect(mode == "absent" && method == .post)
                texts.append(data.adding(["id": Payload("T-" + locale)]))
            } else {
                #expect(mode == "empty" && method == .patch)
                let index = try #require(texts.firstIndex { $0.id == data.id })
                texts[index]["attributes"] = texts[index].attributes.adding(data.attributes)
            }
            routes[localePath] = .array(infos)
            routes[textPath] = .array(texts)
            throw URLError(.networkConnectionLost)
        }
        let plan = try await source.service.call("plan_metadata_changes", selection)
        #expect(plan["operations"].array.count == 8)
        let journal = try await source.service.call("apply_plan", plan.approval)
        if mode == "unexpected" {
            #expect(journal["state"] == "partial")
            #expect(await provider.writes.count == 1)
        } else {
            #expect(journal["state"] == "complete")
            #expect(await provider.writes.count == 8)
            let next = try await source.service.call("plan_metadata_changes", selection)
            #expect(next["noOp"] == true)
        }
    }

    /// Detect unmanaged subcategory loss before approving a top-level change.
    @Test(arguments: [true, false]) func category(_ hasSubcategory: Bool) async throws {
        let path = "/v1/appInfos/INFO"
        let relationships: Payload = [
            "primaryCategory": .link("appCategories", "OTHER"), "secondaryCategory": ["data": .null],
            "primarySubcategoryOne": hasSubcategory ? .link("appCategories", "CHILD") : ["data": .null],
            "primarySubcategoryTwo": ["data": .null], "secondarySubcategoryOne": ["data": .null],
            "secondarySubcategoryTwo": ["data": .null],
        ]
        await provider.set(path, ["id": "INFO", "type": "appInfos", "relationships": relationships])
        await provider.set("/v1/appCategories", [["type": "appCategories", "id": "UTILITIES"]])
        let args = selection.adding(["manageCategories": true, "domains": ["appInfo"]])
        if hasSubcategory {
            await expectCode("subcategoryImpact") { try await source.service.call("plan_metadata_changes", args) }
            #expect(await provider.writes.isEmpty)
            return
        }
        let plan = try await source.service.call("plan_metadata_changes", args)
        let category = try #require(plan["operations"].array.first { $0["key"] == "categories" })
        await provider.onWrite { route, method, data, routes in
            #expect(method == .patch && route == path)
            #expect(data["relationships"] == ["primaryCategory": .link("appCategories", "UTILITIES")])
            var item = try #require(routes[path])
            item["relationships"] = relationships.adding(data["relationships"])
            routes[path] = item
            return item
        }
        let journal = try await source.service.call(
            "apply_plan", plan.approval.adding(["operationIds": [category["id"]]]))
        #expect(journal["state"] == "complete")
        #expect(await provider.writes == [path])
    }

    /// A shared version can be created only through explicit selection of its domain.
    @Test func initialVersion() async throws {
        let path = "/v1/apps/123/appStoreVersions"
        await provider.set(path, [])
        await expectCode("versionNotFound") { try await source.service.call("plan_metadata_changes", selection) }
        let args = selection.adding(["domains": ["version"]])
        let plan = try await source.service.call("plan_metadata_changes", args)
        await provider.onWrite { route, method, data, routes in
            #expect(method == .post && route == "/v1/appStoreVersions")
            #expect(data["relationships"]["app"]["data"]["id"] == "123")
            let version = data.adding([
                "id": "NEW", "attributes": data.attributes.adding(["appVersionState": "PREPARE_FOR_SUBMISSION"]),
            ])
            routes[path] = [version]
            return version
        }
        let journal = try await source.service.call("apply_plan", plan.approval)
        #expect(journal["state"] == "complete")
        let next = try await source.service.call("plan_metadata_changes", args)
        #expect(next["noOp"] == true)
    }
}
