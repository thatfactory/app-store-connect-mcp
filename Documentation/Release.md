# Release and publication

## Swift cutover

Version `0.3.0` keeps the public package and command names and targets macOS 26+ on Apple silicon and Intel. The prior TypeScript version remains available as `@thatfactory/app-store-connect-mcp@0.2.2`. Follow [Native npm distribution](Distribution.md) for installing, testing, publishing, recovering interrupted uploads and rolling back.

Only create a GitHub release with owner authorization after the reviewed change reaches `main` and passes all checks. The `release: published` trigger starts npm publication under `candidate`. The tag must exactly match `package.json`. GitHub Actions verifies the release commit and its main ancestry. The trusted self-hosted Mac runs Swift tests and stages both signed executables and the parent launcher. A separate Intel job verifies the exact artifacts. The GitHub-hosted OIDC job uses environment `npm-publish` to publish verified archives. Promotion to `latest` follows registry checks on both architectures.

The one-time owner-authenticated npm bootstrap for the original parent package was completed for `0.1.0`. Each new native package needs independent setup. Trusted-publisher changes require owner authorization. Verify that every package uses repository `thatfactory/app-store-connect-mcp`, workflow `publish.yml` and environment `npm-publish` with direct publication enabled. Avoid storing npm or App Store Connect credentials in Actions.

Keep provider writes disabled during upgrade and rollback. Preserve existing plan and journal files. Use status and read-only provider evidence to reconcile uncertain outcomes before creating a new plan. A process restart invalidates pending in-memory approvals. Never infer permission to resubmit a remote operation from the presence of a journal.

## Compatibility checks

The comparison reference is the published `0.2.2` package and its [release source](https://github.com/thatfactory/app-store-connect-mcp/releases/tag/0.2.2). Keep a separate installation pinned to the integrity in [Distribution](Distribution.md). Use a temporary checkout with synthetic data, an empty environment apart from the executable search path, and no provider credentials. Wait for the `initialize` result before sending `notifications/initialized` or listing tools.

The Swift cutover retains the 25 tool definitions, annotations, schemas and 13 resource entries under protocol version `2025-11-25`. Run `npm run schemas:check` to verify the discovery manifests and the bundled capability and schema files against the reference. The operations guide and server version identify the new release. Legacy `liveVerified` capability entries describe the prior server's acceptance history. Swift migration tests use synthetic providers only.

Compare JSON values independently of object key order. Invalid arguments still return a text-only MCP tool error, with schema-oriented wording instead of Zod diagnostics. Domain failures retain their codes and execution dispositions with sanitized messages. Review environment references require a nonempty value of at most 4,096 UTF-16 units. The [recovery procedure](Plan-and-Apply.md#upgrading-and-rolling-back) describes the additional journal checks.

## Earlier TypeScript releases

Known evidence limits remain part of the release record. Discovery, export, multi-locale text synchronization, and commerce readback have live evidence. Screenshot synchronization also has live macOS evidence: ten original JPEGs across five locales reached COMPLETE with matching MD5 values and exact ordering; final reconciliation returned noOp. Recovery retained a verified upload and removed only explicitly planned abandoned or stalled reservations. Signing lifecycle and review submission use mocked Apple responses. Review readiness cannot guarantee Apple acceptance, generic availability mutation remains manual, and initial App Store app creation remains a website bootstrap.

Version `0.2.0` adds external TestFlight for iOS and tvOS. Live MCP testing verified an existing internal group, external group creation with its link disabled, public enrollment with a tester cap, dedicated join-link retrieval, no-op repeat plans, and rejection of internal-only builds on both platforms. The test app had no eligible builds. Fixtures cover both platform memberships, review transitions, notification requests, authorization, stale plans, redaction, and lost responses. Live attachment, beta review, notification behavior, and device installation via the link remain unverified.

GitHub release `0.2.0` remains available at its original tag. Its publishing run stopped during Linux validation before uploading to npm. Version `0.2.1` was the first npm release with TestFlight support.

Version `0.2.2` accepts all four App Store Connect prerelease platform values. MCP fixtures verify exact build attachment and localized notes for native macOS and visionOS and for iPad and Apple Watch builds reported as iOS. Live attachment and installation on these devices still require eligible builds.
