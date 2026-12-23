import Foundation

/// Domain dispatch is shared by the wire adapter and deterministic tests.
struct Service: Sendable {
    let config: Configuration
    let catalog: Catalog
    let api: ASCClient
    let plans: PlanEngine
    let transfer: @Sendable (StoragePart, Data) async throws -> Void
    init(
        config: Configuration, catalog: Catalog, send: @escaping Transport.Send = Transport.send,
        transfer: @escaping @Sendable (StoragePart, Data) async throws -> Void = { try await $0.transfer($1) }
    ) {
        self.config = config
        self.transfer = transfer
        plans = PlanEngine(config)
        self.catalog = catalog
        self.api = ASCClient(config.environment, send: send)
    }
    /// Route validated arguments to the selected operation.
    func invoke(_ name: String, _ args: Payload) async throws -> Payload {
        switch name {
        case "get_capabilities": return catalog.capabilities.adding(config.gates)
        case "validate_repository": return try Repository(args, config: config, catalog: catalog).report
        case "list_apps":
            let apps = try await api.apps(args)
            let limit = args["limit"].integer ?? 20
            return [
                "apps": .array(Array(apps.prefix(limit))), "total": Payload(apps.count),
                "truncated": Payload(apps.count > limit),
            ]
        case "get_app_store_state": return try await api.state(args)
        case "export_app_store_state": return try await export(api.state(args), to: args["destination"].text)
        case "prepare_app_record": return try await api.prepare(args)
        case "apply_plan", "submit_for_review", "apply_testflight_distribution":
            return try await plans.apply(args, mode: name)
        case "get_operation_status": return try await plans.status(args)
        case "get_bundle_id_state": return try await bundleState(args["identifier"].text)
        case "plan_provisioning_changes": return try await plans.create { try await provisioning(args, $0) }
        case "plan_metadata_changes": return try await plans.create { try await metadata(args, $0) }
        case "plan_commerce_changes": return try await plans.create { try await commerce(args, $0) }
        case "plan_signing_changes": return try await plans.create { try await signing(args, $0) }
        case "get_provisioning_resources": return try await api.publicInventory(args)
        case "download_signing_artifact": return try await api.artifact(args, config.roots)
        case "plan_screenshot_changes": return try await plans.create { try await screenshots(args, $0) }
        case "inspect_xcode_project": return try XcodeInspection.inspect(args, roots: config.roots)
        case "check_release_readiness": return try await submission(args, planning: false, proposing: false).extra
        case "plan_submission":
            return try await plans.create { try await submission(args, planning: true, proposing: $0) }
        case "get_testflight_state", "get_testflight_join_link":
            return try await betaState(args, link: name == "get_testflight_join_link")
        case "plan_testflight_configuration": return try await plans.create { try await betaConfiguration(args, $0) }
        case "plan_testflight_distribution": return try await plans.create { try await betaDistribution(args, $0) }
        default: throw ServerError("unknownTool", "Unknown tool.")
        }
    }
}
