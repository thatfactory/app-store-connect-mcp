import Darwin
import Foundation

/// Reports static proposals from one explicitly selected Xcode target, without executing project code.
struct XcodeInspection {
    private let files: RepositoryFiles
    private let args: Payload
    private let project: String
    private let directory: String
    private let objects: Payload
    private var unresolved: [String] = []
    private var provenance: [String] = []
    private var settings: Payload = [:]
    private var expansionBudget = 131_072

    /// Inspect only files within the selected checkout under an approved root.
    static func inspect(_ args: Payload, roots: [String]) throws -> Payload {
        var inspection = try Self(args, roots: roots)
        return try inspection.report()
    }

    // MARK: - Static selection

    /// Open the exact project through the same bounded file inventory used by repository validation.
    private init(_ args: Payload, roots: [String]) throws {
        self.args = args
        let path = args["project"].text
        guard RepositoryFiles.safe(path), path.hasSuffix(".xcodeproj") else {
            throw ServerError("unsafePath", "Select a contained project path.")
        }
        files = try RepositoryFiles(args["root"].text, roots)
        project = path + "/project.pbxproj"
        directory = ((files.root + "/" + path) as NSString).deletingLastPathComponent
        let document = try Self.decode(try files.read(project, required: true))
        objects = document["objects"]
        let owner = objects[document["rootObject"].text]
        guard objects.isObject, owner.isObject, objects.object.values.allSatisfy(\.isObject) else {
            throw Self.invalidProject
        }
        if let workspace = args["workspace"].string {
            try inspectWorkspace(workspace)
        }
        settings = try configuration(owner, scope: "project")
    }

    /// Check direct workspace membership without following workspace links or evaluating XML.
    private mutating func inspectWorkspace(_ path: String) throws {
        guard RepositoryFiles.safe(path), path.hasSuffix(".xcworkspace") else {
            throw ServerError("unsafePath", "Select a contained workspace path.")
        }
        guard let bytes = try files.read(path + "/contents.xcworkspacedata", required: true),
            let xml = String(data: bytes, encoding: .utf8), !xml.contains("<!ENTITY"), !xml.contains("<!DOCTYPE")
        else {
            throw Self.invalidProject
        }
        let folder = (path as NSString).deletingLastPathComponent
        let references = xml.matches(of: #/<FileRef\s+location\s*=\s*"group:([^"]+)"/#)
        let direct = references.contains { match in
            let reference = String(match.1)
            let relative = folder.isEmpty ? reference : folder + "/" + reference
            return (relative as NSString).standardizingPath == args["project"].text
        }
        if !direct || xml.contains(#/<Group\b/#) {
            unresolved.append(
                "Workspace membership or nested groups require manual resolution; explicit project inspected independently."
            )
        }
    }

    /// Select a unique configuration and keep external or conditional settings visibly provisional.
    private mutating func configuration(_ owner: Payload, scope: String) throws -> Payload {
        let ids = objects[owner["buildConfigurationList"].text]["buildConfigurations"]
        guard ids.isArray, ids.strings.count == ids.array.count else {
            throw Self.invalidProject
        }
        let entries = ids.strings.map { objects[$0] }
        guard entries.allSatisfy(\.isObject) else {
            throw Self.invalidProject
        }
        let matches = entries.filter { $0["name"] == args["configuration"] }
        guard matches.count == 1, let selected = matches.first else {
            throw ServerError(
                "configurationSelectionRequired", "Select an exact configuration present in project and target.")
        }
        if selected.has("baseConfigurationReference") {
            unresolved.append("\(scope): external xcconfig settings require manual resolution")
        }
        let values = selected.has("buildSettings") ? selected["buildSettings"] : [:]
        guard values.isObject else {
            throw Self.invalidProject
        }
        if values.object.keys.contains(where: { $0.contains("[") }) {
            unresolved.append("\(scope): conditional build settings require manual resolution")
        }
        provenance.append("\(project):\(scope):\(args["configuration"].text)")
        return values
    }

    /// Merge project and target settings, giving the explicit selection precedence.
    private mutating func report() throws -> Payload {
        let matches = objects.object.filter {
            $0.value["isa"] == "PBXNativeTarget" && $0.value["name"] == args["target"]
        }
        guard matches.count == 1, let (identifier, target) = matches.first else {
            throw ServerError(
                "targetSelectionRequired", "Select one exact native target. Duplicate names are ambiguous.")
        }
        guard
            ["com.apple.product-type.application", "com.apple.product-type.app-extension"].contains(
                target["productType"].text)
        else {
            throw ServerError("unsupportedTarget", "Select an app or an explicitly included app extension.")
        }
        let overrides = try configuration(target, scope: "target " + identifier)
        settings = settings.adding(overrides).adding([
            "SRCROOT": Payload(directory), "PROJECT_DIR": Payload(directory), "TARGET_NAME": args["target"],
        ])
        var result = args.only(["project", "target", "configuration", "platform"])
        result["targetId"] = Payload(identifier)
        result["productType"] = target["productType"]
        if let bundle = try resolve("PRODUCT_BUNDLE_IDENTIFIER"), !bundle.isEmpty {
            result["bundleIdentifier"] = Payload(bundle)
        }
        if let team = try resolve("DEVELOPMENT_TEAM"), !team.isEmpty {
            result["developmentTeam"] = Payload(team)
        }
        try checkPlatform()
        let entitlements = try readEntitlements()
        let sandbox = try resolve("ENABLE_APP_SANDBOX") == "YES"
        if !unresolved.isEmpty {
            result["valuesAreProvisional"] = true
        }
        var seen: Set<String> = []
        return result.adding([
            "issuerIdIsNotDevelopmentTeam": true,
            "unresolved": .array(unresolved.filter { seen.insert($0).inserted }.map { Payload($0) }),
            "provenance": .array(provenance.map { Payload($0) }), "sourceHashes": files.hashes,
            "capabilityMappingVersion": "1", "capabilities": Self.mapEntitlements(entitlements),
            "sandboxEnabled": Payload(sandbox), "projectModified": false,
            "limitations": [
                "Static inspection only; no xcodebuild or dependency resolution.",
                "External xcconfig and conditional build settings are not evaluated; resolve reported gaps before registration.",
                "Inspection proposals never automatically include other targets or mutate project files.",
            ],
        ])
    }

    // MARK: - Build settings

    /// Resolve simple variable references with a shared budget to bound repeated expansions.
    private mutating func resolve(_ key: String, seen: [String] = []) throws -> String? {
        try Task.checkCancellation()
        guard !seen.contains(key), seen.count < 20 else {
            unresolved.append("\(key): cyclic or deep substitution")
            return nil
        }
        guard let raw = settings[key].string else {
            if settings.has(key) {
                unresolved.append("\(key): non-string value")
            }
            return nil
        }
        guard raw.utf8.count < expansionBudget else {
            throw ServerError("inputLimit", "Static build setting expansion exceeds its limit.")
        }
        expansionBudget -= raw.utf8.count + 1
        var position = raw.startIndex
        var output = ""
        for match in raw.matches(of: #/\$\(([^)]+)\)|\$\{([^}]+)\}/#) {
            guard let variable = match.1 ?? match.2 else {
                throw Self.invalidProject
            }
            guard let value = try resolve(String(variable), seen: seen + [key]) else {
                unresolved.append("\(key): unresolved \(variable)")
                return nil
            }
            output += raw[position..<match.range.lowerBound] + value
            position = match.range.upperBound
        }
        output += raw[position...]
        return output.contains("$") ? nil : output
    }

    /// Reject mismatched platforms while preserving uncertainty about automatic SDK choices.
    private mutating func checkPlatform() throws {
        let names = ["MAC_OS": "macosx", "IOS": "iphoneos", "TV_OS": "appletvos", "VISION_OS": "xros"]
        guard let expected = names[args["platform"].text] else {
            throw Self.invalidProject
        }
        let sdk = try resolve("SDKROOT")
        let supported = try resolve("SUPPORTED_PLATFORMS")?.split(whereSeparator: \.isWhitespace)
        let automatic = sdk == nil || sdk == "auto" || sdk == ""
        guard automatic || sdk == expected, supported?.contains(Substring(expected)) != false else {
            throw ServerError("platformMismatch", "Explicit platform does not match the selected static SDKROOT.")
        }
        if automatic && supported == nil {
            unresolved.append("SDKROOT: platform cannot be confirmed statically")
        }
    }

    /// Resolve entitlement paths relative to the project folder and recheck containment at read time.
    private mutating func readEntitlements() throws -> Payload {
        guard let file = try resolve("CODE_SIGN_ENTITLEMENTS"), !file.isEmpty else {
            return [:]
        }
        let path = (file.hasPrefix("/") ? file : directory + "/" + file)
        // Preserve the canonical /private prefix on macOS while resolving project-relative ../ segments.
        var components: [Substring] = []
        for component in path.split(separator: "/") where component != "." {
            if component == ".." {
                _ = components.popLast()
            } else {
                components.append(component)
            }
        }
        let normalized = "/" + components.joined(separator: "/")
        guard !file.utf8.contains(0), RepositoryFiles.contains(files.root, normalized), normalized != files.root else {
            throw ServerError("unsafePath", "Entitlements must remain in the approved checkout.")
        }
        let relative = String(normalized.dropFirst(files.root == "/" ? 1 : files.root.count + 1))
        let value = try Self.decode(try files.read(relative, required: true))
        provenance.append(relative)
        return value
    }

    // MARK: - Capabilities

    /// Classify known entitlement keys without exposing values or asserting provider state.
    static func mapEntitlements(_ values: Payload) -> Payload {
        let rules: [String: (String, String?)] = [
            "aps-environment": ("PUSH_NOTIFICATIONS", nil),
            "com.apple.developer.aps-environment": ("PUSH_NOTIFICATIONS", nil),
            "com.apple.developer.associated-domains": ("ASSOCIATED_DOMAINS", nil),
            "com.apple.developer.game-center": ("GAME_CENTER", nil),
            "com.apple.developer.applesignin": (
                "APPLE_ID_AUTH", "Review Sign in with Apple primary/group configuration."
            ),
            "com.apple.security.application-groups": (
                "APP_GROUPS", "Register and associate the exact App Group identifiers manually."
            ),
            "com.apple.developer.icloud-container-identifiers": (
                "ICLOUD", "Register and associate the exact iCloud containers manually."
            ),
            "com.apple.developer.in-app-payments": (
                "APPLE_PAY", "Merchant identifiers and certificates need separate setup."
            ),
        ]
        let local: Set<String> = [
            "app-sandbox", "network.client", "network.server", "files.user-selected.read-only",
            "files.user-selected.read-write",
            "files.downloads.read-only", "files.downloads.read-write", "device.audio-input", "device.camera",
            "device.usb", "print",
        ]
        let ignored: Set<String> = [
            "application-identifier", "com.apple.application-identifier", "com.apple.developer.team-identifier",
            "get-task-allow",
            "keychain-access-groups",
        ]
        var proposals: [Payload] = []
        var sandbox: [Payload] = []
        var unknown: [Payload] = []
        for key in values.object.keys.sorted() {
            if let (capability, setup) = rules[key] {
                guard values[key] != false else {
                    continue
                }
                var item: Payload = [
                    "capability": Payload(capability), "confidence": setup == nil ? "high" : "requiresSetup",
                    "entitlement": Payload(key),
                    "provenance": "Static entitlement key; proposal only, not proof of portal state.",
                ]
                if let setup {
                    item["setup"] = Payload(setup)
                }
                proposals.append(item)
            } else if key.hasPrefix("com.apple.security."),
                local.contains(String(key.dropFirst("com.apple.security.".count)))
            {
                sandbox.append(Payload(key))
            } else if !ignored.contains(key) {
                unknown.append(Payload(key))
            }
        }
        return ["proposals": .array(proposals), "sandboxOnly": .array(sandbox), "unresolved": .array(unknown)]
    }

    // MARK: - Static plist decoding

    private static let invalidProject = ServerError("invalidProject", "Unable to decode the bounded static project.")

    /// Decode only the supplied bytes with a fixed system tool, no shell and no inherited credentials.
    private static func decode(_ data: Data?) throws -> Payload {
        guard let data, data.range(of: Data("<!ENTITY".utf8)) == nil else {
            throw invalidProject
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/plutil")
        process.arguments = ["-convert", "json", "-o", "-", "--", "-"]
        process.environment = [:]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
            fcntl(writer.fileDescriptor, F_SETFL, O_NONBLOCK) == 0
        else {
            throw invalidProject
        }
        do {
            try process.run()
        } catch {
            throw invalidProject
        }
        defer {
            if process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var sent = 0
        while sent < data.count {
            try wait(writer, for: POLLOUT, deadline: deadline)
            let count = data.withUnsafeBytes { bytes in
                Darwin.write(writer.fileDescriptor, bytes.baseAddress?.advanced(by: sent), bytes.count - sent)
            }
            if count < 0 && (errno == EINTR || errno == EAGAIN) {
                continue
            }
            guard count > 0 else {
                throw invalidProject
            }
            sent += count
        }
        try writer.close()
        var bytes = Data()
        let reader = output.fileHandleForReading
        while true {
            try wait(reader, for: POLLIN, deadline: deadline)
            let chunk = reader.availableData
            if chunk.isEmpty {
                break
            }
            guard bytes.count + chunk.count <= 2_097_152 else {
                throw invalidProject
            }
            bytes.append(chunk)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0, let value = try? Payload.parse(bytes), value.isObject else {
            throw invalidProject
        }
        return value
    }

    /// Keep a single cancellation-aware deadline across both pipes.
    private static func wait(_ handle: FileHandle, for event: Int32, deadline: ContinuousClock.Instant) throws {
        var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(event), revents: 0)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let status = poll(&descriptor, 1, 50)
            if status > 0 {
                return
            }
            if status < 0 && errno != EINTR {
                break
            }
        }
        throw invalidProject
    }
}
