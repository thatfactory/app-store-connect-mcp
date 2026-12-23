import CryptoKit
import Foundation

/// One bounded offline validation. Only the diagnostic projection leaves this process.
final class Repository {
    static let platforms = ["macOS": "MAC_OS", "iOS": "IOS", "tvOS": "TV_OS", "visionOS": "VISION_OS"]
    static let reviewNames = [
        "contactFirstName": "APPSTORE_REVIEW_FIRST_NAME", "contactLastName": "APPSTORE_REVIEW_LAST_NAME",
        "contactPhone": "APPSTORE_REVIEW_PHONE", "contactEmail": "APPSTORE_REVIEW_EMAIL",
        "demoAccountName": "APPSTORE_REVIEW_DEMO_USERNAME", "demoAccountPassword": "APPSTORE_REVIEW_DEMO_PASSWORD",
    ]
    static let textFiles = [
        "description": "description.txt", "keywords": "keywords.txt", "promotionalText": "promotional-text.txt",
        "whatsNew": "whats-new.txt",
    ]
    let files: RepositoryFiles
    let catalog: Catalog
    let environment: [String: String]
    let selection: Payload
    let domains: Set<String>
    private(set) var desired: Payload = [:]
    private(set) var secrets: Payload = [:]
    private(set) var images: Payload = [:]
    private(set) var diagnostics: [Payload] = []
    private var measurements: Payload = [:]
    private var measurementCount = 0
    var app: Payload { desired["app.json"] }
    var locales: [String] { selection.has("locales") ? selection["locales"].strings : app["localizations"].strings }
    var prefix: String { "versions/" + selection["platform"].text + "/" + selection["version"].text }
    var valid: Bool { !diagnostics.contains(where: { $0["severity"] == "error" }) }
    var report: Payload {
        let sorted = diagnostics.sorted { lhs, rhs in
            let fields = ["path", "field", "rule"]
            return fields.map { lhs[$0].text }.lexicographicallyPrecedes(fields.map { rhs[$0].text })
        }
        return [
            "valid": Payload(valid), "diagnostics": .array(Array(sorted.prefix(200))),
            "diagnosticCount": Payload(sorted.count), "truncated": Payload(sorted.count > 200),
            "filesChecked": Payload(files.hashes.object.count), "measurements": measurements,
        ]
    }
    /// Validate exactly the selected locale, domain and version scope.
    init(_ input: Payload, config: Configuration, catalog: Catalog) throws {
        self.catalog = catalog
        environment = config.environment
        selection = try catalog.arguments(
            "validate_repository", input.only(["root", "domains", "locales", "platform", "version"]))
        files = try RepositoryFiles(selection["root"].text, config.roots)
        domains =
            selection.has("domains")
            ? Set(selection["domains"].strings)
            : Set([
                "appInfo", "versionMetadata", "version", "review", "screenshots", "commerce", "provisioning",
                "testflightGroups", "testflightLocalizations", "testflightReview", "testflightBuildNotes",
            ])
        try validate()
        try Task.checkCancellation()
    }
    /// Reject invalid plans even when some files did parse.
    func requireValid() throws {
        guard valid else {
            throw ServerError("invalidRepository", "Validate the selected repository inputs before planning.")
        }
    }
    /// Resolve only schema-approved references, retaining literal values unchanged.
    func resolved(_ record: Payload) -> Payload {
        .object(record.object.mapValues { $0.has("env") ? secrets[$0["env"].text] : $0 })
    }
    // MARK: - Private
    /// Collect stable diagnostics without reflecting submitted values.
    private func issue(
        _ path: String, _ field: String, _ rule: String, _ message: String, _ locale: String? = nil,
        advisory: Bool = false
    ) {
        var item: Payload = [
            "path": Payload(path), "field": Payload(field), "rule": Payload(rule), "message": Payload(message),
            "severity": advisory ? "advisory" : "error",
        ]
        if let locale { item["locale"] = Payload(locale) }
        diagnostics.append(item)
    }
    /// Convert file access failures to local validation diagnostics.
    private func read(_ path: String, _ required: Bool = false, _ limit: Int = 1_048_576) -> Data? {
        do { return try files.read(path, required: required, limit: limit) } catch {
            issue(
                path, "", (error as? ServerError)?.code ?? "unreadableFile",
                "Use an unchanged regular file contained in the approved root.")
            return nil
        }
    }
    /// Validate a JSON document before trusting any of its paths or environment references.
    @discardableResult private func json(_ path: String, _ name: String, _ required: Bool = false) -> Payload? {
        guard let data = read(path, required) else { return nil }
        guard String(data: data, encoding: .utf8) != nil else {
            issue(path, "", "invalidUtf8", "Save this file as valid UTF-8.")
            return nil
        }
        do {
            let value = try Payload.parse(data)
            let fields = Catalog.violations(value, catalog.schemas[name] ?? .null)
            if !fields.isEmpty {
                for field in fields {
                    issue(path, field, "schemaViolation", "Check the published schema for this document.")
                }
                return nil
            }
            desired[path] = value
            return value
        } catch {
            issue(
                path, "", ServerError.safe(error).code,
                "Use strict JSON without duplicate keys or executable configuration.")
            return nil
        }
    }
    /// Flag placeholder and credential-bearing URLs.
    private func url(_ value: Payload, _ path: String, _ field: String) {
        guard let string = value.string else { return }
        guard let item = URL(string: string), ["http", "https"].contains(item.scheme?.lowercased()), item.user == nil,
            item.password == nil, let host = item.host?.lowercased(), !host.isEmpty,
            !host.matches(#"\.(invalid|test|example)$"#),
            !["localhost", "example.com", "example.org", "example.net"].contains(host)
        else {
            issue(
                path, field, "invalidUrl",
                "Supply an owner-reviewed public HTTP(S) URL without credentials or placeholders.")
            return
        }
    }
    /// Detect ambiguous identities without reordering authored lists.
    private func unique(_ values: [String], _ file: String, _ field: String) {
        if Set(values).count != values.count {
            issue(file, field, "duplicateValue", "Remove duplicate entries; their order is otherwise preserved.")
        }
    }
    /// Resolve allowlisted variables in memory only.
    private func references(_ record: Payload, _ path: String) {
        for (field, item) in record.object where item.has("env") {
            let name = item["env"].text
            guard
                name == Self.reviewNames[field]
                    || (field == "feedbackEmail" && name == "APPSTORE_TESTFLIGHT_FEEDBACK_EMAIL"),
                let value = environment[name], !value.trimmed.isEmpty, value.utf16.count <= 4096
            else {
                issue(path, field, "missingReviewSecret", "Supply a non-empty, bounded environment value.")
                continue
            }
            secrets[name] = Payload(value)
        }
    }
    /// Normalize exactly one trailing newline and keep length measurements in all supported units.
    private func text(_ file: String, _ field: String, _ limit: Int, _ locale: String? = nil, required: Bool = false) {
        guard let data = read(file, required) else { return }
        guard let original = String(data: data, encoding: .utf8) else {
            issue(file, "", "invalidUtf8", "Save this file as valid UTF-8.")
            return
        }
        var value = original.replacingOccurrences(of: "\r\n", with: "\n")
        if value.hasSuffix("\n") { value.removeLast() }
        if original != value {
            issue(
                file, field, "normalizedNewline", "CRLF and one terminal newline are normalized for upload.", locale,
                advisory: true)
        }
        if measurementCount < 100 {
            measurements[file] = [
                "codePoints": Payload(value.unicodeScalars.count), "utf16Units": Payload(value.utf16.count),
                "graphemes": Payload(value.count), "utf8Bytes": Payload(value.utf8.count),
            ]
            measurementCount += 1
        }
        let bytes = ["keywords", "notes"].contains(field)
        if (bytes ? value.utf8.count : value.utf16.count) > limit {
            issue(
                file, field, "fieldLimit",
                "Limit is \(limit) \(bytes ? "UTF-8 bytes":"conservative UTF-16 units"); edit the source explicitly.",
                locale)
        }
        if value.matches(#"(?i)\b(TODO|TBD|PLACEHOLDER)\b|example\.invalid"#) {
            issue(file, field, "placeholder", "Replace placeholder content before synchronization.", locale)
        }
        if required && value.trimmed.isEmpty {
            issue(file, field, "missingContent", "Supply explicit text for the selected locale.", locale)
        }
        if field == "keywords" {
            if value.matches(#"[\r\n]"#) {
                issue(file, field, "singleLine", "Keywords must be one comma-separated line.", locale)
            }
            let words = value.components(separatedBy: ",")
            if words.contains(where: { $0 != $0.trimmed }) || Set(words.map(\.trimmed)).count != words.count {
                issue(
                    file, field, "keywordAdvice",
                    "Review separator whitespace and repeated keywords; content was not changed.", locale,
                    advisory: true)
            }
        }
        desired[file] = Payload(value)
    }
    /// Resolve the application manifest before inspecting optional domain files.
    private func validate() throws {
        guard let app = json("app.json", "app", true) else { return }
        let languages = app["localizations"].strings
        unique(app["platforms"].strings, "app.json", "platforms")
        unique(languages, "app.json", "localizations")
        if !languages.contains(app["app"]["primaryLocale"].text) {
            issue("app.json", "app.primaryLocale", "localeCoverage", "Include the primary locale in intended coverage.")
        }
        if app.has("project") && !RepositoryFiles.safe(app["project"]["path"].text) {
            issue(
                "app.json", "project.path", "unsafePath",
                "Project inspection paths must be repository-relative and contained.")
        }
        for locale in locales where !languages.contains(locale) {
            issue(
                "app.json", "localizations", "unmanagedLocale", "Selected locale is not declared in app.json.", locale)
        }
        if domains.contains("appInfo") {
            url(app["defaults"]["privacyPolicyUrl"], "app.json", "defaults.privacyPolicyUrl")
            for locale in locales {
                let file = "info/\(locale).json"
                guard let info = json(file, "info") else { continue }
                url(info["privacyPolicyUrl"], file, "privacyPolicyUrl")
                for field in ["name", "subtitle"] where info[field].text.matches(#"(?i)\b(TODO|TBD|PLACEHOLDER)\b"#) {
                    issue(file, field, "placeholder", "Replace placeholder text before synchronization.", locale)
                }
            }
        }
        if domains.contains("commerce"), let value = json("commerce.json", "commerce") {
            unique(value["availability"]["territories"].strings, "commerce.json", "availability.territories")
        }
        if domains.contains("provisioning") { json("provisioning.json", "provisioning") }
        let directories = ["macOS", "iOS", "tvOS", "visionOS"].filter {
            app["platforms"].strings.contains(Self.platforms[$0] ?? "")
                && (!selection.has("platform") || selection["platform"].text == $0)
        }
        try beta(directories)
        if domains.isDisjoint(with: ["versionMetadata", "version", "review", "screenshots"]) { return }
        if directories.isEmpty {
            issue("app.json", "platforms", "platformMismatch", "Selected platform is not declared.")
        }
        var count = 0
        for directory in directories {
            let path = "versions/" + directory
            for version in versions(path) {
                try Task.checkCancellation()
                count += 1
                try validateVersion(path + "/" + version, directory, version)
            }
        }
        if count == 0 {
            issue(
                "versions", "", "missingVersion",
                "Add an explicit platform/version directory for selected version domains.")
        }
    }
    /// Bound directory traversal for both beta notes and store versions.
    private func versions(_ prefix: String) -> [String] {
        if let version = selection["version"].string { return [version] }
        do {
            return try files.directories(prefix).filter { version in
                guard version.matches(#"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"#) else {
                    issue(prefix, "", "unsafePath", "Use a supported marketing version directory.")
                    return false
                }
                return true
            }
        } catch {
            issue(prefix, "", "unsafePath", "Version directory must be contained and bounded.")
            return []
        }
    }
    /// Keep optional TestFlight files separate from required explicit selections.
    private func beta(_ directories: [String]) throws {
        let required = selection.has("domains")
        let file = "testflight/groups.json"
        if domains.contains("testflightGroups"), let manifest = json(file, "testflight-groups", required) {
            let groups = manifest["groups"].object.values
            if groups.count > 100 { issue(file, "groups", "inputLimit", "Declare at most 100 managed groups.") }
            for key in ["name", "groupId"] { unique(groups.compactMap { $0[key].string }, file, "groups." + key) }
        }
        if domains.contains("testflightLocalizations") {
            for locale in locales {
                let path = "testflight/localizations/\(locale).json"
                guard let item = json(path, "testflight-localization", required) else { continue }
                if item.object.isEmpty {
                    issue(path, "", "missingContent", "Supply explicit beta information for this locale.", locale)
                }
                for field in ["marketingUrl", "privacyPolicyUrl"] { url(item[field], path, field) }
                references(item, path)
            }
        }
        if domains.contains("testflightReview") {
            let path = "testflight/review.json"
            let notes = "testflight/review-notes.txt"
            let review = json(path, "testflight-review") ?? [:]
            references(review, path)
            text(notes, "notes", 4000)
            if required && review.object.isEmpty && desired[notes].text.isEmpty {
                issue(path, "", "missingContent", "Supply selected beta review details or review notes.")
            }
        }
        if domains.contains("testflightBuildNotes") {
            if required && (!selection.has("platform") || !selection.has("version") || directories.count != 1) {
                issue(
                    "testflight/build-notes", "", "buildNotesSelection",
                    "Select an exact platform declared in app.json and its marketing version.")
                return
            }
            for directory in directories {
                let path = "testflight/build-notes/" + directory
                for version in versions(path) {
                    try Task.checkCancellation()
                    for locale in locales {
                        text("\(path)/\(version)/\(locale).txt", "whatsNew", 4000, locale, required: required)
                    }
                }
            }
        }
    }
    /// Validate a single version without crossing the selected locale boundaries.
    private func validateVersion(_ prefix: String, _ directory: String, _ version: String) throws {
        let path = prefix + "/version.json"
        guard let manifest = json(path, "version", true) else { return }
        if manifest["platform"].text != Self.platforms[directory] || manifest["versionString"].text != version {
            issue(path, "", "versionMismatch", "Platform and versionString must exactly match the directory.")
        }
        if domains.contains("versionMetadata") {
            url(manifest["defaults"]["supportUrl"], path, "defaults.supportUrl")
            for locale in locales {
                let local = prefix + "/localizations/" + locale + "/"
                let file = local + "metadata.json"
                if let item = json(file, "metadata") {
                    for field in ["supportUrl", "marketingUrl"] { url(item[field], file, field) }
                }
                for (field, name) in Self.textFiles {
                    text(
                        local + name, field, field == "keywords" ? 100 : field == "promotionalText" ? 170 : 4000, locale
                    )
                }
            }
        }
        if domains.contains("review") {
            let file = prefix + "/review.json"
            if let review = json(file, "review") { references(review, file) }
            text(prefix + "/review-notes.txt", "notes", 4000)
        }
        if domains.contains("screenshots") {
            for locale in locales {
                let file = prefix + "/localizations/" + locale + "/screenshots.json"
                guard let item = json(file, "screenshots"), item["sets"].has("APP_DESKTOP") else { continue }
                let field = "sets.APP_DESKTOP"
                let sources = item["sets"]["APP_DESKTOP"].strings
                if directory != "macOS" { issue(file, field, "displayMismatch", "APP_DESKTOP requires macOS.") }
                unique(sources, file, field)
                if sources.isEmpty {
                    issue(
                        file, field, "explicitEmptySet", "An empty array requests destructive clearing.", advisory: true
                    )
                }
                for source in sources {
                    try Task.checkCancellation()
                    guard RepositoryFiles.safe(source) else {
                        issue(file, field, "unsafePath", "Screenshot paths must remain within AppStore.")
                        continue
                    }
                    guard source.matches(#"(?i)\.(png|jpe?g)$"#) else {
                        issue(source, "", "imageFormat", "Screenshot sources must be PNG or JPEG.")
                        continue
                    }
                    if let data = read(source, true, 33_554_432) {
                        do { images[source] = try Screenshot.validate(data, source) } catch {
                            let failure = ServerError.safe(error)
                            issue(source, "", failure.code, failure.message)
                        }
                    }
                    if !source.contains("/\(locale)/") {
                        issue(
                            file, field, "sharedLocaleAsset",
                            "Review the explicit shared source; no language fallback was inferred.", advisory: true)
                    }
                }
            }
        }
    }
}
