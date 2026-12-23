import Darwin
import Foundation

/// Private sibling state is a durable audit record, never a source of executable operations.
struct JournalStore: Sendable {
    let directory: String
    let identifier: String
    var planPath: String { directory + "/" + identifier + ".plan.json" }
    /// Contain both the checkout and the state directory under an approved root.
    init(_ root: String, _ identifier: String, roots: [String]) throws {
        let parent = (root as NSString).deletingLastPathComponent
        guard RepositoryFiles.canonical(root) == root,
            roots.contains(where: { RepositoryFiles.contains($0, parent) && RepositoryFiles.contains($0, root) }),
            UUID(uuidString: identifier) != nil
        else {
            throw ServerError(
                "unsafeRoot",
                "Plan state requires an approved checkout containing AppStore and its sibling state directory.")
        }
        directory = parent + "/.appstore-connect-mcp"
        self.identifier = identifier
        try PrivateFiles.directory(directory)
    }
    /// Serialize checks against other Swift processes sharing this checkout.
    func acquire() throws -> Int32 {
        let descriptor = try PrivateFiles.openDirectory(directory)
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw ServerError("busy", "Another plan for this target is executing.")
        }
        return descriptor
    }
    /// Unlock explicitly so concurrent system-tool launches cannot prolong ownership through a copied descriptor.
    static func release(_ descriptor: Int32) {
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
    }
    /// Fail closed on old undecodable or uncertain journals before allowing new writes.
    func requireReconciled() throws {
        let incomplete = ServerError(
            "reconciliationRequired",
            "Inspect and reconcile prior operations before creating or executing a fresh plan.")
        let files = try RepositoryFiles(directory, [directory])
        guard files.root == directory, let handle = opendir(directory) else { throw incomplete }
        defer { closedir(handle) }
        var remaining = 4000
        while let entry = readdir(handle) {
            remaining -= 1
            guard remaining >= 0 else { throw incomplete }
            var record = entry.pointee
            let length = Int(record.d_namlen)
            let name = withUnsafeBytes(of: &record.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            guard name.hasSuffix(".journal.json") else { continue }
            guard let data = try files.read(name, required: true), let journal = try? Payload.parse(data) else {
                throw incomplete
            }
            if journal.has("sessionId") {
                guard journal["sessionId"].text + ".journal.json" == name, journal["stage"] == "complete" else {
                    throw incomplete
                }
                continue
            }
            guard
                journal["planId"].text + ".journal.json" == name,
                journal["operations"].isArray, ["planned", "partial", "complete"].contains(journal["state"].text),
                journal["operations"].array.allSatisfy({
                    ["notStarted", "confirmed", "reconciled", "failed"].contains($0["state"].text)
                })
            else { throw incomplete }
        }
    }
    /// Persist an immutable plan or an atomic synchronized journal.
    func save(_ value: Payload, plan: Bool = false) throws {
        let data = try value.encoded() + Data([10])
        guard data.count <= 1_048_576 else {
            throw ServerError("planTooLarge", "Plan artifact exceeds the local size limit.")
        }
        try PrivateFiles.write(
            data, directory: directory, name: identifier + (plan ? ".plan.json" : ".journal.json"), replace: !plan)
    }
}
