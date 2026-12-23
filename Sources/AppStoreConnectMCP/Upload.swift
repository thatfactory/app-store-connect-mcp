import Foundation
import HTTPTypes

/// One reservation, one commit and read-only recovery of either ambiguous outcome.
struct Upload: Sendable {
    let root: String
    let roots: [String]
    let api: ASCClient
    let image: Payload
    let setID: String
    let transfer: @Sendable (StoragePart, Data) async throws -> Void
    /// Bind each byte range to a fresh read of the approved source.
    func bytes() throws -> Data {
        let files = try RepositoryFiles(root, roots)
        guard files.root == root, let data = try files.read(image["path"].text, required: true, limit: 33_554_432),
            data.count == image["size"].integer, data.sha256 == image["sha256"].text
        else { throw ServerError("sourceChanged", "Screenshot bytes changed after approval.") }
        return data
    }
    /// Verify reservation membership and keep no signed URLs in journals.
    func checked(_ raw: Payload, _ receipt: Payload) throws -> Payload {
        let item = try ASCClient.resource(raw, "appScreenshots", ["fileName", "fileSize", "sourceFileChecksum"])
        guard item.attributes["fileName"] == receipt["fileName"], item.attributes["fileSize"] == receipt["size"],
            !receipt.has("screenshotId") || item["id"] == receipt["screenshotId"]
        else { throw ServerError("reservationMismatch", "Screenshot reservation does not match the recorded source.") }
        let parent = raw["relationships"]["appScreenshotSet"]["data"]
        if parent.has("id") && parent.id != setID {
            throw ServerError("wrongParent", "Screenshot belongs to another set.")
        }
        let state = raw.attributes["assetDeliveryState"]["state"]
        guard ["AWAITING_UPLOAD", "UPLOAD_COMPLETE", "COMPLETE", "FAILED"].contains(state.text) else {
            throw ServerError("unknownAssetState", "Unknown asset processing state.")
        }
        if item.attributes["sourceFileChecksum"] != .null
            && !item.attributes["sourceFileChecksum"].text.matches("^[0-9a-fA-F]{32}$")
        {
            throw ServerError("invalidChecksum", "Invalid source checksum.")
        }
        return raw
    }
    /// Verify membership independently when Apple omits the parent relationship.
    func read(_ receipt: Payload) async throws -> Payload {
        let identifier = receipt["screenshotId"].text
        let raw = try await checked(
            api.request("/v1/appScreenshots/\(identifier)?include=appScreenshotSet")["data"], receipt)
        if !raw["relationships"]["appScreenshotSet"]["data"].has("id") {
            let members = try await api.many("/v1/appScreenshotSets/\(setID)/appScreenshots", "appScreenshots")
            guard members.count <= 10, members.contains(where: { $0.id == identifier }) else {
                throw ServerError("wrongParent", "Screenshot membership could not be verified.")
            }
        }
        return raw
    }
    /// Persist a random marker before POST and retain the reservation across interruptions.
    func start(_ session: String) async throws -> String {
        let source = (image["path"].text as NSString).lastPathComponent
        guard !source.matches(#"[\x00-\x1f]"#), source.utf8.count <= 160 else {
            throw ServerError("invalidScreenshotTarget", "Select a bounded plain source filename.")
        }
        _ = try bytes()
        let set = try await api.one("/v1/appScreenshotSets/" + setID, "appScreenshotSets", ["screenshotDisplayType"])
        guard set.id == setID, set.attributes["screenshotDisplayType"] == "APP_DESKTOP" else {
            throw ServerError("displayMismatch", "The exact destination set must be APP_DESKTOP.")
        }
        let path = "/v1/appScreenshotSets/\(setID)/appScreenshots"
        let prior = try await api.many(path, "appScreenshots").map(\.id)
        guard prior.count < 10 else { throw ServerError("setFull", "Apply required removals before uploading.") }
        let store = try JournalStore(root, session, roots: roots)
        let filename = Payload("mcp-" + session + "-" + source)
        var receipt = image.only(["sha256", "md5", "size"]).adding([
            "sessionId": Payload(session), "setId": Payload(setID), "fileName": filename, "sourceName": Payload(source),
            "transferredOffsets": [],
        ])
        func save(_ stage: String) throws {
            receipt["stage"] = Payload(stage)
            receipt["updatedAt"] = Payload(Date().ISO8601Format())
            try store.save(receipt)
        }
        try save("reserving")
        do {
            let request: Payload = [
                "data": [
                    "type": "appScreenshots", "attributes": ["fileName": filename, "fileSize": image["size"]],
                    "relationships": ["appScreenshotSet": .link("appScreenshotSets", setID)],
                ]
            ]
            do {
                let response = try await api.request("/v1/appScreenshots", .post, request)
                guard let value = try? checked(response["data"], receipt) else {
                    throw ServerError(
                        "invalidReservation", "Reservation response could not be verified.", "outcomeUnknown")
                }
                receipt["screenshotId"] = value["id"]
            } catch let failure as ServerError where failure.disposition == "outcomeUnknown" {
                receipt["code"] = Payload(failure.code)
                try save("reserveUnknown")
                let candidates = try await api.list(path).filter {
                    !prior.contains($0.id) && $0.attributes["fileName"] == filename
                        && $0.attributes["fileSize"] == image["size"]
                }
                guard candidates.count == 1, let item = candidates.first else { throw failure }
                receipt["screenshotId"] = try checked(item, receipt)["id"]
            }
            receipt = receipt.excluding(["code"])
            try save("reserved")
            let item = try await read(receipt)
            guard item.attributes["assetDeliveryState"]["state"] == "AWAITING_UPLOAD" else {
                throw ServerError("reservationMismatch", "Reservation is no longer waiting for upload.")
            }
            let parts = try StoragePart.parts(item.attributes["uploadOperations"], image["size"].integer ?? 0)
            for part in parts {
                try save("transferring")
                do { try await transfer(part, bytes()) } catch let failure as ServerError
                    where ["uploadTransportFailed", "uploadRateLimited"].contains(failure.code)
                    || (failure.details["status"].integer ?? 0) >= 500
                {
                    try await Task.sleep(for: .milliseconds(100))
                    try await transfer(part, bytes())
                }
                receipt["transferredOffsets"] = .array(receipt["transferredOffsets"].array + [Payload(part.offset)])
                try save("transferring")
            }
            _ = try bytes()
            try save("committing")
            do {
                try await api.request(
                    "/v1/appScreenshots/" + item.id, .patch,
                    [
                        "data": [
                            "type": "appScreenshots", "id": item["id"],
                            "attributes": ["uploaded": true, "sourceFileChecksum": image["md5"]],
                        ]
                    ])
                try save("processing")
            } catch let failure as ServerError where failure.disposition == "outcomeUnknown" {
                try save("commitUnknown")
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            while ContinuousClock.now < deadline {
                try Task.checkCancellation()
                let current = try await read(receipt)
                let state = current.attributes["assetDeliveryState"]
                if state["state"] == "FAILED" {
                    let known = [
                        "INVALID_IMAGE", "IMAGE_TOO_LARGE", "INVALID_IMAGE_SIZE", "INVALID_IMAGE_DIMENSIONS",
                        "UPLOAD_FAILED", "INVALID_FILE", "FILE_SIZE_MISMATCH",
                    ]
                    receipt["diagnosticCodes"] = Payload(
                        state["errors"].array.prefix(20).map {
                            known.contains($0["code"].text) ? $0["code"].text : "UNCLASSIFIED_ASSET_ERROR"
                        })
                    throw ServerError("assetProcessingFailed", "Apple could not process the asset.")
                }
                if state["state"] == "COMPLETE", let checksum = current.attributes["sourceFileChecksum"].string {
                    guard checksum.lowercased() == image["md5"].text else {
                        throw ServerError("checksumMismatch", "Readback checksum mismatch.")
                    }
                    try save("complete")
                    return item.id
                }
                try await Task.sleep(for: .seconds(1))
            }
            throw ServerError("screenshotProcessingPending", "Inspect the pending reservation.")
        } catch {
            let failure = ServerError.safe(error)
            receipt["code"] = Payload(failure.code)
            let phase = receipt["stage"].text
            try save(
                Task.isCancelled
                    ? "cancelled"
                    : phase == "transferring"
                        ? "transferFailed"
                        : ["reserveUnknown", "processing", "commitUnknown"].contains(phase) ? phase : "failed")
            throw ServerError(
                failure.code, "Inspect the retained upload journal before creating a fresh plan.", "outcomeUnknown")
        }
    }
}
