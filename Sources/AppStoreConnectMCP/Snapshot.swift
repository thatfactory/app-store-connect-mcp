import Foundation

/// A stable local binding and the remote keys whose changes can affect this plan.
struct Snapshot: Sendable {
    let binding: Payload
    init(files: RepositoryFiles, account: String, action: Payload, family: String, inventory: Payload) throws {
        binding = [
            "root": Payload(files.root), "domain": "signing", "credentialContext": Payload(account),
            "target": ["resourceFamily": Payload(family)], "inputs": files.hashes,
            "secretFingerprint": Payload(try ASCClient.fingerprint(action)), "rulesVersion": "signing-1",
        ]
        remote = ["inventory": inventory]
    }
    var remote: Payload
    var changes: [Change] = []
    var summary: Payload?
    var extra: Payload = [:]
    var root: String { binding["root"].text }
    var domain: String { binding["domain"].text }
    /// Bind account, target, all source hashes, resolved secret fingerprints and rule version.
    init(
        _ domain: String, _ repository: Repository, _ account: String, _ target: Payload, remote: Payload = [:],
        rules: String? = nil, inputs: Payload = [:]
    ) throws {
        binding = [
            "root": Payload(repository.files.root), "domain": Payload(domain), "credentialContext": Payload(account),
            "target": target, "inputs": repository.files.hashes.adding(inputs),
            "secretFingerprint": Payload(try ASCClient.fingerprint(repository.secrets)),
            "rulesVersion": Payload(rules ?? domain + "-1"),
        ]
        self.remote = remote
    }
}
