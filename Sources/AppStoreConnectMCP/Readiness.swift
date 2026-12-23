import Foundation

/// Release checks are derived from exact, non-secret observations and explicitly identify manual evidence.
struct Readiness: Sendable {
    let release: Payload
    var behavior: Payload {
        let type = release["releaseType"]
        let date = release["earliestReleaseDate"]
        let warning: String
        switch type {
        case "AFTER_APPROVAL": warning = "Apple approval may publish this version automatically."
        case "SCHEDULED":
            warning =
                "Apple approval may publish this version on its configured schedule"
                + (date.string.map { " beginning " + $0 } ?? "") + "."
        case "MANUAL": warning = "Apple approval retains manual release control."
        default: warning = "Release behavior is unavailable or unsupported."
        }
        return ["releaseType": type, "earliestReleaseDate": date, "warning": Payload(warning)]
    }
    var active: [Payload] {
        release["submissions"].array.filter {
            $0["platform"] == release["build"]["platform"] && $0["state"] != "COMPLETE"
        }
    }
    var drafts: [Payload] { active.filter { $0["state"] == "READY_FOR_REVIEW" } }
    var draft: Payload { drafts.first ?? .null }
    var submitted: Payload {
        active.first(where: {
            $0["state"] != "READY_FOR_REVIEW"
                && $0["items"].array.contains(where: { $0["versionId"] == release["versionId"] })
        }) ?? .null
    }
    var conflict: Payload {
        if drafts.count > 1 { return "Multiple compatible draft submissions exist." }
        if active.count - drafts.count > 1 { return "Multiple active submissions exist." }
        if active.count > drafts.count && submitted == .null {
            return "Another active submission for this platform contains unrelated items."
        }
        if draft["items"].array.count > 1
            || draft["items"].array.contains(where: { $0["versionId"] != release["versionId"] })
        {
            return "The compatible draft contains unrelated items that would also be submitted."
        }
        if draft["items"].array.contains(where: { $0["state"] != "READY_FOR_REVIEW" }) {
            return "The exact draft item is not ready for review."
        }
        return .null
    }
    /// Evaluate each blocker independently and never infer owner confirmations.
    func checks(_ local: Repository) -> [Payload] {
        var checks: [Payload] = []
        func add(_ name: String, _ valid: Bool, _ evidence: Payload, _ remediation: String = "", manual: Bool = false) {
            let status: Payload = valid ? "verified" : manual ? "manualVerificationRequired" : "blocked"
            var check: Payload = ["name": Payload(name), "status": status, "evidence": evidence]
            if !remediation.isEmpty { check["remediation"] = Payload(remediation) }
            checks.append(check)
        }
        let errors = local.diagnostics.filter { $0["severity"] == "error" }
        add(
            "repository", errors.isEmpty,
            [
                "errorCount": Payload(errors.count),
                "errors": .array(errors.prefix(100).map { $0.only(["path", "rule"]) }),
            ], errors.isEmpty ? "" : "Resolve selected release repository diagnostics.")
        let already = ["WAITING_FOR_REVIEW", "IN_REVIEW", "COMPLETING", "COMPLETE"].contains(submitted["state"].text)
        add(
            "versionState", ASCClient.editableVersion.contains(release["versionState"].text) || already,
            ["versionId": release["versionId"], "state": release["versionState"]],
            "Select an editable version or inspect its existing submission.")
        let build = release["build"]
        add(
            "build", build["processingState"] == "VALID" && build["expired"] == false,
            build.only(["buildNumber", "processingState", "expired"]).adding([
                "buildId": build["id"], "selectedOnVersion": Payload(release["currentBuildId"] == build["id"]),
            ]), "Select an exact processed, unexpired build for the same app/platform/version.")
        let intended = local.locales
        let locales = release["locales"].array
        let missing = intended.filter { locale in !locales.contains(where: { $0["locale"].text == locale }) }
        add(
            "localizations", missing.isEmpty, ["required": Payload(intended.sorted()), "missing": Payload(missing)],
            "Synchronize every declared release locale.")
        add(
            "metadataSync", release["metadataDrift"].array.isEmpty, ["differences": release["metadataDrift"]],
            "Synchronize the explicitly managed metadata before submission.")
        let problems = intended.compactMap { locale -> Payload? in
            let sets = locales.first(where: { $0["locale"].text == locale })?["desktopSets"].array ?? []
            let states = sets.flatMap { $0["states"].strings }
            if sets.count == 1 && !states.isEmpty && states.allSatisfy({ $0 == "COMPLETE" }) { return nil }
            return ["locale": Payload(locale), "setCount": Payload(sets.count), "states": Payload(states)]
        }
        add(
            "screenshots", problems.isEmpty && release["screenshotDrift"].array.isEmpty,
            ["displayType": "APP_DESKTOP", "problems": .array(problems), "differences": release["screenshotDrift"]],
            "Supply genuine screenshots, synchronize their exact order and bytes, and wait for COMPLETE processing in each declared locale."
        )
        let review = release["review"]
        let demo = review["demoAccountRequired"]
        let required =
            ["contactFirstName", "contactLastName", "contactPhone", "contactEmail"]
            + (demo.enabled ? ["demoAccountName", "demoAccountPassword"] : [])
        let absent = required.filter { !review["presentFields"].strings.contains($0) }
        add(
            "reviewContact", demo.isBool && absent.isEmpty && !release["reviewDrift"].enabled,
            [
                "presentFields": Payload(review["presentFields"].strings), "demoAccountRequired": demo,
                "managedValuesMatch": Payload(!release["reviewDrift"].enabled), "missing": Payload(absent),
            ], "Synchronize explicitly managed review details and provide required contacts and demo credentials.")
        let commerce = release["commerce"]
        let available = commerce["availability"]["territories"].array.filter { $0["available"].enabled }
        let manual = commerce["availabilityComparison"]["manualActionRequired"].enabled
        let price = commerce["price"]["current"].isObject
        add(
            "priceAndAvailability", price && !available.isEmpty && !release["commercePriceDrift"].enabled && !manual,
            [
                "hasCurrentPrice": Payload(price), "configuredTerritoryCount": Payload(available.count),
                "managedPriceDiffers": release["commercePriceDrift"],
                "availabilityManualActionRequired": Payload(manual),
            ],
            "Synchronize the explicitly managed current base price, apply requested availability manually, and create a fresh readiness check."
        )
        let statuses = Set(available.flatMap { $0["contentStatuses"].strings }).sorted()
        add(
            "distributionRestrictions", !statuses.contains(where: { $0.hasPrefix("CANNOT_SELL") }),
            ["contentStatuses": Payload(statuses)], "Resolve or confirm App Store Connect distribution restrictions.",
            manual: true)
        add(
            "privacyDeclarations", false,
            ["apiEvidence": "No audited privacy-declaration completeness endpoint is used."],
            "Owner must verify App Privacy answers in App Store Connect.", manual: true)
        add(
            "ageRating", false, ["apiEvidence": "No audited age-rating completeness endpoint is used."],
            "Owner must verify the current age rating.", manual: true)
        add(
            "exportCompliance", build["usesNonExemptEncryption"] == false,
            ["usesNonExemptEncryption": build["usesNonExemptEncryption"]],
            "Owner must resolve export compliance for this exact build.", manual: true)
        add(
            "agreementsAndRegionalObligations", false,
            ["inference": "No legal answer is inferred from metadata or source."],
            "Owner must verify agreements, trader status and regional obligations.", manual: true)
        add(
            "activeSubmission",
            conflict == .null && !["UNRESOLVED_ISSUES", "CANCELING"].contains(submitted["state"].text),
            [
                "draftId": draft["id"], "submittedId": submitted["id"],
                "state": submitted == .null ? draft["state"] : submitted["state"], "conflict": conflict,
            ],
            conflict.string
                ?? (submitted == .null ? "" : "Resolve the current submission state before a new submission."))
        add(
            "releaseBehavior", ["MANUAL", "AFTER_APPROVAL", "SCHEDULED"].contains(behavior["releaseType"].text),
            behavior, "Resolve the exact release behavior before submission.")
        checks.append([
            "name": "reviewAcceptance", "status": "notApplicable",
            "evidence": ["guarantee": "Passing readiness cannot guarantee Apple review acceptance."],
        ])
        return checks
    }
}
