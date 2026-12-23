import Foundation
import Testing

/// Verify the checked-in release gate using local GitHub API responses only.
struct ReleaseTests {
    private let workflow: String

    /// Read the exact workflow text without depending on the caller's working directory.
    init() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        workflow = try String(contentsOf: root.appendingPathComponent(".github/workflows/publish.yml"), encoding: .utf8)
    }

    /// Publishing requires a trusted environment and inspected artifacts from the same commit.
    @Test func publicationBoundary() throws {
        let components = workflow.components(separatedBy: "\n  publish:\n")
        try #require(components.count == 2)
        let build = components[0]
        let publish = components[1].components(separatedBy: "\n  verify-arm:")[0]
        #expect(build.contains("types: [published]"))
        #expect(build.contains("workflow_dispatch:"))
        #expect(build.contains("cancel-in-progress: false"))
        #expect(build.contains("ref: ${{ github.sha }}"))
        #expect(build.contains("run: swift test --disable-automatic-resolution"))
        #expect(build.contains("swift Scripts/Distribution.swift stage"))
        #expect(build.contains("needs.preflight.outputs.digest"))
        #expect(!build.contains("id-token: write"))
        #expect(publish.contains("needs: [preflight, intel]"))
        #expect(publish.contains("environment: npm-publish"))
        #expect(publish.contains("id-token: write"))
        #expect(publish.contains("contents: read"))
        #expect(publish.contains("swift Scripts/Distribution.swift publish"))
        #expect(!publish.contains("swift build"))
        #expect(!workflow.contains("NODE_AUTH_TOKEN"))
        #expect(!workflow.contains("NPM_TOKEN"))
        #expect(!workflow.contains("APPSTORE_CONNECT_API"))
    }

    /// Accept only published, non-prerelease tags resolving to the selected commit on main.
    @Test(arguments: [
        [String: String](), ["TEST_TYPE": "tag"], ["TEST_STATUS": "ahead"],
        ["RELEASE_TAG": "bad;tag"], ["TEST_TYPE": "tree"], ["TEST_SHA": String(repeating: "b", count: 40)],
        ["TEST_STATUS": "behind"], ["TEST_STATUS": "diverged"], ["TEST_DRAFT": "true"],
        ["TEST_PRERELEASE": "true"], ["GITHUB_REF": "refs/heads/main"],
    ])
    func immutableRelease(_ changes: [String: String]) throws {
        let start = try #require(workflow.range(of: "        run: |\n")?.upperBound)
        let end = try #require(workflow[start...].range(of: "\n      - uses: actions/checkout")?.lowerBound)
        let body = String(workflow[start..<end])
        let script = #"""
            gh() {
              case "$2" in
                */git/ref/tags/*) printf '%s\t%s\n' "$TEST_SHA" "$TEST_TYPE" ;;
                */git/tags/*) printf '%s\tcommit\n' "$TEST_SHA" ;;
                */compare/*) printf '%s\n' "$TEST_STATUS" ;;
                */releases/tags/*) printf '{"draft":%s,"prerelease":%s}\n' "$TEST_DRAFT" "$TEST_PRERELEASE" ;;
                *) exit 99 ;;
              esac
            }
            """# + "\n" + body
        let sha = String(repeating: "a", count: 40)
        let defaults = [
            "PATH": "/usr/bin:/bin", "GITHUB_REPOSITORY": "example/synthetic", "GITHUB_SHA": sha,
            "RELEASE_TAG": "0.1.1", "GITHUB_REF": "refs/tags/0.1.1", "TEST_SHA": sha, "TEST_TYPE": "commit",
            "TEST_STATUS": "identical", "TEST_DRAFT": "false", "TEST_PRERELEASE": "false",
        ]
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/bin/bash")
        command.environment = defaults.merging(changes) { _, value in value }
        command.arguments = ["-euo", "pipefail", "-c", script]
        command.standardOutput = FileHandle.nullDevice
        try command.run()
        command.waitUntilExit()
        let allowed = changes.isEmpty || changes["TEST_TYPE"] == "tag" || changes["TEST_STATUS"] == "ahead"
        #expect((command.terminationStatus == 0) == allowed)
    }
}
