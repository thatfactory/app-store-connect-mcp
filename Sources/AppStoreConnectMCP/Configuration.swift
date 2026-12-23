import Foundation

/// Capture trust decisions exactly once at startup and never source repository environments.
struct Configuration: Sendable {
    var roots: [String] = []
    var writes = false
    var submission = false
    var beta = false
    let environment: [String: String]
    /// Parse absolute allowed roots and independent write gates.
    init(_ arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        self.environment = environment
        var iterator = arguments.makeIterator()
        while let option = iterator.next() {
            switch option {
            case "--allow-writes": writes = true
            case "--allow-submission": submission = true
            case "--allow-beta-distribution": beta = true
            case "--allowed-root":
                guard let path = iterator.next(), path.hasPrefix("/") else {
                    throw ServerError(
                        "invalidConfiguration", "Each allowed root must be an absolute existing directory.")
                }
                guard let canonical = RepositoryFiles.canonical(path), RepositoryFiles.directory(canonical) else {
                    throw ServerError("invalidConfiguration", "An allowed root is not an accessible directory.")
                }
                if !roots.contains(canonical) { roots.append(canonical) }
            default: throw ServerError("invalidConfiguration", "Unknown command-line option. Use --help.")
            }
        }
        if !writes && submission {
            throw ServerError(
                "invalidConfiguration", "Submission requires --allow-writes as well as --allow-submission.")
        }
        if !writes && beta {
            throw ServerError(
                "invalidConfiguration",
                "TestFlight distribution requires --allow-writes as well as --allow-beta-distribution.")
        }
    }
    var gates: Payload {
        [
            "allowedRootCount": Payload(roots.count), "allowWrites": Payload(writes),
            "allowSubmission": Payload(submission), "allowBetaDistribution": Payload(beta),
        ]
    }
}
