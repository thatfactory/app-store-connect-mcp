import CryptoKit
import Foundation

/// Owns the sole in-memory path from a reviewed plan to provider mutation.
actor PlanEngine {
    typealias Capture = @Sendable (_ proposing: Bool) async throws -> Snapshot
    /// Stored approvals and journals never cross a process restart.
    private struct Record: Sendable {
        let capture: Capture
        let snapshot: Snapshot
        let expires: Date
        let hash: Data
        let store: JournalStore
        var journal: Payload
    }
    private let key = SymmetricKey(size: .bits256)
    private let config: Configuration
    private let now: @Sendable () -> Date
    private var records: [String: Record] = [:]
    private var active = false
    init(_ config: Configuration, now: @escaping @Sendable () -> Date = { Date() }) {
        self.config = config
        self.now = now
    }
    /// Publish only the redacted projection, with an authenticated digest of the complete operation set.
    func create(_ capture: @escaping Capture) async throws -> Payload {
        var snapshot = try await capture(true)
        guard records.count < 100 else {
            throw ServerError(
                "planLimit",
                "This process has reached its 100-plan limit; inspect journals and restart before creating more plans.")
        }
        snapshot.changes = try ordered(snapshot.changes, domain: snapshot.domain)
        let identifier = UUID().uuidString.lowercased()
        let created = now()
        let expires = created.addingTimeInterval(900)
        let store = try JournalStore(snapshot.root, identifier, roots: config.roots)
        let lock = try store.acquire()
        defer { JournalStore.release(lock) }
        try store.requireReconciled()
        var plan: Payload = [
            "planId": Payload(identifier), "createdAt": stamp(created), "expiresAt": stamp(expires),
            "target": snapshot.binding["target"], "rulesVersion": snapshot.binding["rulesVersion"],
            "noOp": Payload(snapshot.changes.isEmpty),
        ]
        if let summary = snapshot.summary { plan["summary"] = summary }
        let internalPlan = plan.adding([
            "binding": snapshot.binding, "remote": snapshot.remote,
            "operations": .array(snapshot.changes.map(\.internalValue)),
        ])
        let bytes = try internalPlan.encoded()
        guard bytes.count <= 4_194_304 else {
            throw ServerError("planTooLarge", "Internal plan exceeds the 4 MiB limit; select a smaller scope.")
        }
        let hash = Data(HMAC<SHA256>.authenticationCode(for: bytes, using: key))
        plan["operations"] = .array(snapshot.changes.map(\.review))
        plan["digest"] = Payload(hash.hex)
        let entries: [Payload] = snapshot.changes.map {
            ["id": Payload($0.id), "approved": false, "state": "notStarted", "updatedAt": stamp(created)]
        }
        let journal: Payload = [
            "planId": Payload(identifier), "digest": plan["digest"], "state": "planned", "operations": .array(entries),
            "updatedAt": stamp(created),
        ]
        try store.save(plan, plan: true)
        try store.save(journal)
        records[identifier] = Record(
            capture: capture, snapshot: snapshot, expires: expires, hash: hash, store: store, journal: journal)
        plan["planPath"] = Payload(store.planPath)
        return plan.adding(snapshot.extra)
    }
    /// Revalidate the exact approved subset, then durably mark each attempt before dispatch.
    func apply(_ args: Payload, mode: String) async throws -> Payload {
        if mode == "submit_for_review" && !config.submission {
            throw ServerError(
                "submissionDisabled", "Restart with both --allow-writes and --allow-submission before submitting.")
        }
        if mode == "apply_testflight_distribution" && !config.beta {
            throw ServerError(
                "betaDistributionDisabled",
                "Restart with both --allow-writes and --allow-beta-distribution before applying a TestFlight distribution plan."
            )
        }
        guard config.writes else {
            throw ServerError("readOnly", "Restart with the independently authorized write flag before applying.")
        }
        guard args["authorization"]["confirmedByHost"].enabled else {
            throw ServerError(
                "approvalRequired", "The host must authorize the exact operation subset; a digest alone is not consent."
            )
        }
        var record = try lookup(args["planId"].text)
        let snapshot = record.snapshot
        let expected =
            snapshot.domain == "submission"
            ? "submit_for_review"
            : snapshot.domain == "testflightDistribution" ? "apply_testflight_distribution" : "apply_plan"
        guard mode == expected else {
            let code =
                expected == "submit_for_review"
                ? "submissionForbidden"
                : expected == "apply_testflight_distribution"
                    ? "betaDistributionForbidden"
                    : mode == "submit_for_review" ? "invalidSubmissionApproval" : "invalidBetaDistributionApproval"
            throw ServerError(code, "Use the dedicated executor for this plan.")
        }
        let digest = args["digest"].text
        let actual = Array(digest.utf8)
        let required = Array(record.hash.hex.utf8)
        guard actual.count == required.count, zip(actual, required).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0,
            now() < record.expires
        else { throw ServerError("stalePlan", "Plan digest or expiry is invalid.") }
        guard record.journal["state"] == "planned" else {
            throw ServerError("planConsumed", "This plan has already begun; replan incomplete work from current state.")
        }
        let ids = args["operationIds"].strings
        let selected = Set(ids)
        let changes = snapshot.changes.filter { selected.contains($0.id) }
        guard changes.count == ids.count else {
            throw ServerError("invalidApproval", "Approval contains unknown or repeated operations.")
        }
        if mode == "submit_for_review"
            && (changes.count != snapshot.changes.count
                || changes.contains(where: { $0.review["kind"] != "submission" }))
        {
            throw ServerError(
                "invalidSubmissionApproval", "Submission requires every operation in an exact submission-only plan.")
        }
        guard changes.allSatisfy({ selected.isSuperset(of: $0.dependencies) }) else {
            throw ServerError("missingDependency", "Approve the required dependency subset or create a new plan.")
        }
        guard !active else { throw ServerError("busy", "Another plan for this target is executing.") }
        active = true
        defer { active = false }
        let lock = try record.store.acquire()
        defer { JournalStore.release(lock) }
        try record.store.requireReconciled()
        var current = try await record.capture(false)
        try check(current, snapshot.binding, snapshot.remote)
        var entries = record.journal["operations"].array
        for index in entries.indices { entries[index]["approved"] = Payload(selected.contains(entries[index].id)) }
        record.journal["state"] = "running"
        try persist(&record, entries)
        var observed = current.summary
        do {
            for (index, change) in snapshot.changes.enumerated() where selected.contains(change.id) {
                try Task.checkCancellation()
                let before = try await record.capture(false)
                try check(before, snapshot.binding, current.remote)
                guard now() < record.expires else { throw ServerError("stalePlan", "Plan expired before dispatch.") }
                entries[index]["state"] = "inFlight"
                entries[index]["beforeHash"] = Payload(try ASCClient.fingerprint(before.remote))
                entries[index]["updatedAt"] = stamp(now())
                try persist(&record, entries)
                Diagnostics.inFlight.record()
                observed = nil
                var failure: ServerError?
                do {
                    try Task.checkCancellation()
                    try await change.dispatch(before.remote)
                } catch let error as ServerError { failure = error } catch {
                    failure = ServerError("executionInterrupted", "Inspect the durable journal.", "outcomeUnknown")
                }
                if let failure, failure.disposition != "outcomeUnknown" {
                    entries[index]["state"] = "failed"
                    entries[index]["code"] = Payload(failure.code)
                    entries[index] = entries[index].adding(failure.details.only(["validationErrors"]))
                    entries[index]["updatedAt"] = stamp(now())
                    observed = before.summary
                    break
                }
                guard let after = try? await record.capture(false), after.binding == snapshot.binding,
                    change.verify(after.remote)
                else {
                    entries[index]["state"] = "outcomeUnknown"
                    entries[index]["code"] = Payload(failure?.code ?? "postconditionUnverified")
                    entries[index]["updatedAt"] = stamp(now())
                    Diagnostics.uncertain.record()
                    break
                }
                observed = after.summary
                entries[index] = try confirmed(entries[index], change, after.remote, recovered: failure != nil)
                if before.remote.excluding(Array(change.affects)) != after.remote.excluding(Array(change.affects)) {
                    entries[index]["code"] = "concurrentChange"
                    break
                }
                try persist(&record, entries)
                current = after
            }
        } catch {
            record.journal["state"] = "partial"
            try persist(&record, entries)
            throw error
        }
        try finish(&record, entries)
        if mode == "apply_testflight_distribution", let observed {
            return record.journal.adding(["testflight": observed])
        }
        return record.journal
    }
    /// Poll only approved uncertain entries and never replay an operation.
    func status(_ args: Payload) async throws -> Payload {
        var record = try lookup(args["planId"].text)
        guard args["poll"].enabled, record.journal["state"] == "partial" else { return record.journal }
        guard !active else { throw ServerError("busy", "Another operation is executing.") }
        active = true
        defer { active = false }
        let lock = try record.store.acquire()
        defer { JournalStore.release(lock) }
        var entries = record.journal["operations"].array
        let uncertain = entries.indices.filter {
            entries[$0]["approved"].enabled && ["inFlight", "outcomeUnknown"].contains(entries[$0]["state"].text)
        }
        if uncertain.isEmpty { return record.journal }
        let current = try await record.capture(false)
        guard current.binding == record.snapshot.binding else {
            throw ServerError("stalePlan", "Reconciliation requires the original input, account and target context.")
        }
        for index in uncertain {
            let change = record.snapshot.changes[index]
            if change.verify(current.remote) {
                entries[index] = try confirmed(entries[index], change, current.remote, recovered: true)
            }
        }
        try finish(&record, entries)
        return record.journal
    }
    // MARK: - Private
    /// Keep operation dependencies explicit and acyclic.
    private func ordered(_ changes: [Change], domain: String) throws -> [Change] {
        guard changes.count <= 200 else {
            throw ServerError("planTooLarge", "Select a smaller operation scope (maximum 200 operations).")
        }
        var pending = changes
        var ordered: [Change] = []
        var seen = Set<String>()
        while !pending.isEmpty {
            guard let index = pending.firstIndex(where: { seen.isSuperset(of: $0.dependencies) }) else {
                throw ServerError("invalidPlan", "Unrecognized or cyclic operation dependencies.")
            }
            let change = pending.remove(at: index)
            guard seen.insert(change.id).inserted, change.id.matches("^[A-Za-z0-9:_-]{1,128}$"),
                change.review["domain"].text == domain, !change.key.isEmpty,
                ["create", "update", "remove", "submission"].contains(change.review["kind"].text),
                (domain == "submission") == (change.review["kind"] == "submission")
            else { throw ServerError("invalidPlan", "Unrecognized or duplicate operation.") }
            ordered.append(change)
        }
        return ordered
    }
    /// Check the exact local, account and remote snapshot.
    private func check(_ snapshot: Snapshot, _ binding: Payload, _ remote: Payload) throws {
        guard snapshot.binding == binding, snapshot.remote == remote else {
            throw ServerError("stalePlan", "Local inputs, account or relevant remote state changed; create a new plan.")
        }
    }
    /// Refuse all durable or foreign plans as execution input.
    private func lookup(_ identifier: String) throws -> Record {
        guard let record = records[identifier] else {
            throw ServerError(
                "unknownPlan",
                "Plan is unknown to this server process; reconcile outstanding journals before creating a fresh plan.")
        }
        return record
    }
    /// Include subsecond precision in durable dates.
    private func stamp(_ date: Date) -> Payload {
        Payload(date.ISO8601Format(.iso8601(timeZone: .gmt, includingFractionalSeconds: true)))
    }
    /// Persist before any next write and retain consumed state even on I/O failure.
    private func persist(_ record: inout Record, _ entries: [Payload]) throws {
        record.journal["operations"] = .array(entries)
        record.journal["updatedAt"] = stamp(now())
        records[record.store.identifier] = record
        try record.store.save(record.journal)
    }
    /// Record a verified postcondition without leaking operation payloads.
    private func confirmed(_ entry: Payload, _ change: Change, _ remote: Payload, recovered: Bool) throws -> Payload {
        let ids = change.receipt(remote)
        guard ids.count <= 100, ids.allSatisfy({ $0.matches("^[A-Za-z0-9_-]{1,128}$") }) else {
            throw ServerError("invalidReceipt", "Adapter returned invalid remote identities.")
        }
        if recovered { Diagnostics.reconciled.record() }
        return try entry.excluding(["code"]).adding([
            "state": recovered ? "reconciled" : "confirmed", "remoteIds": Payload(ids),
            "afterHash": Payload(ASCClient.fingerprint(remote)), "updatedAt": stamp(now()),
        ])
    }
    /// A subset succeeds only when every selected operation was verified without a conflict.
    private func finish(_ record: inout Record, _ entries: [Payload]) throws {
        let complete = entries.filter { $0["approved"].enabled }.allSatisfy {
            ["confirmed", "reconciled"].contains($0["state"].text) && !$0.has("code")
        }
        record.journal["state"] = complete ? "complete" : "partial"
        try persist(&record, entries)
    }
}
