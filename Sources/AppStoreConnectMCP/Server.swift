import Foundation
import MCP

/// Exposes the reviewed tool and resource contracts over standard input and output.
@main
struct AppStoreServer {
    static let version = "0.3.0"
    /// Keep stdout exclusively for protocol traffic unless the command is informational.
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            if arguments == ["--help"] {
                FileHandle.standardOutput.write(
                    Data(
                        "app-store-connect-mcp [--allowed-root /absolute/path] [--allow-writes] [--allow-submission] [--allow-beta-distribution]\nLocal stdio MCP. Apple writes require an approved plan.\n"
                            .utf8))
                return
            }
            if arguments == ["--version"] {
                FileHandle.standardOutput.write(Data((version + "\n").utf8))
                return
            }
            let service = try Service(config: Configuration(arguments), catalog: Catalog())
            let server = Server(
                name: "app-store-connect-mcp", version: version,
                capabilities: .init(resources: .init(listChanged: true), tools: .init(listChanged: true)))
            try await register(server, service)
            let signals = [SIGINT, SIGTERM].map { number in
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
                source.setEventHandler { @Sendable in Task { await server.stop() } }
                source.resume()
                return source
            }
            defer { for source in signals { source.cancel() } }
            try await server.start(transport: StdioTransport())
            Diagnostics.running.record()
            try await server.waitUntilFinished()
            Diagnostics.stopped.record()
        } catch {
            Diagnostics.failed.record()
            if let data = try? ServerError.safe(error).payload.encoded() {
                FileHandle.standardError.write(data + Data([10]))
            }
            exit(1)
        }
    }
    /// Register lists in the exact order published by the original server.
    static func register(_ server: Server, _ service: Service) async throws {
        let catalog = service.catalog
        let tools = try catalog.tools.map {
            var tool = try JSONDecoder().decode(Tool.self, from: $0.encoded())
            tool.execution = .taskForbidden
            return tool
        }
        let resources = try catalog.resources.map { try JSONDecoder().decode(Resource.self, from: $0.encoded()) }
        await server.setHandler(for: ListTools.self) { _, _ in .init(tools: tools) }
        await server.setHandler(for: ListResources.self) { _, _ in .init(resources: resources) }
        await server.setHandler(for: ListResourceTemplates.self) { _, _ in .init(templates: []) }
        await server.setHandler(for: ReadResource.self) { request, _ in
            guard let item = resources.first(where: { $0.uri == request.uri }) else {
                throw MCPError.invalidParams("Unknown resource.")
            }
            return .init(contents: [
                .init(uri: item.uri, body: .text(try catalog.read(item.uri)), mimeType: item.mimeType)
            ])
        }
        await server.setHandler(for: CallTool.self) { request, _ in
            do {
                try Task.checkCancellation()
                let args = try catalog.arguments(request.name, Payload.from(request.arguments ?? [:]))
                let result = try await service.invoke(request.name, args)
                let text = try result.serialized()
                if text.utf16.count > 128000 {
                    if result.has("planPath") {
                        let summary = result.only(["planId", "digest", "planPath"]).adding([
                            "detail": "Inspect the local redacted plan before approving exact operations."
                        ])
                        return try .init(content: [.text(summary.serialized())], structuredContent: summary)
                    }
                    throw ServerError("resultTooLarge", "Select a smaller inspection scope.")
                }
                Diagnostics.completed.record()
                return try .init(content: [.text(text)], structuredContent: result)
            } catch {
                (Task.isCancelled ? Diagnostics.cancelled : Diagnostics.failed).record()
                let safe = ServerError.safe(error)
                if safe.code == "invalidArguments" || safe.code == "unknownTool" {
                    let message =
                        safe.code == "unknownTool"
                        ? "MCP error -32602: Unknown tool."
                        : "MCP error -32602: Input validation error: Invalid arguments for tool \(request.name): \(safe.message)"
                    return .init(content: [.text(message)], isError: true)
                }
                let failure = safe.payload
                if request.name == "validate_repository" {
                    return try .init(content: [.text(failure.serialized())], isError: true)
                }
                return try .init(content: [.text(failure.serialized())], structuredContent: failure, isError: true)
            }
        }
    }
}
