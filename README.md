# Helms AI MCP Kit for Swift (`mcp-kit-swift`)

Strict, zero-dependency Swift 6 runtime for the **Helms AI MCP Kit** unified `MCP / CLI -> API` contract, symmetric with `mcp-kit-ts`, `mcp-kit-go`, and `mcp-kit-py`.

> **Canonical Umbrella & Documentation Portal:** [Helms-AI/mcp-kit](https://github.com/Helms-AI/mcp-kit) ([mcp-kit.helms.ai](https://mcp-kit.helms.ai/))

## Highlights

- **Zero External Dependencies:** Pure Swift 6 + `Foundation` (`MCPKit` and `MCPKitTesting` products). Fast builds, tiny static binaries, sub-millisecond CLI/stdio startup, and zero SwiftPM diamond dependency conflicts.
- **Single Command Contract (`CommandSpec<Input, Output, UserContext>`):** Define each operation once with strict `Decodable & Sendable` input, `Encodable & Sendable` output, JSON Schema, access level (`read` | `write` | `destructive`), and optional `readOnlyDescription`.
- **Enforced Parity (`CommandRegistry<UserContext>`):** Enforces `<toolPrefix>_` naming, `[WRITE] ` description prefix on mutating tools, unique `id` / `mcpName` / `cliPath`, and `verifyParity(strict:)`.
- **Dual Adapters over One In-Process Pipeline:**
  - **MCP Stdio JSON-RPC 2.0 Server (`MCPServer`):** Supports both `Content-Length` and NDJSON framing, `initialize`, `ping`, `tools/list`, and `tools/call`, automatically stripping write tools and swapping to `readOnlyDescription` when `readOnly: true` or `x-mcp-read-only: true`.
  - **CLI Dispatcher (`CLIDispatcher`):** Longest-prefix subcommand routing, `--flag value`, `--flag=value`, `--no-flag`, and `--json` / `--input-json`, executing the exact same validation, read-only guard, audit sink, and handler in-process.
- **Runtime Guards, Audit, Health, Compaction & `VendorClient`:** `x-mcp-read-only`, `x-request-id`, `assertNotInKubernetes()`, `AuditWriter` (`MemoryAuditWriter`, `JSONLAuditWriter`, `NopAuditWriter`, `CompositeAuditWriter`), `HealthRegistry` (`/healthz`, `/readyz`), `CompactionBudget`, and origin-guarded, redirect-refusing `VendorClient`.

## Requirements

- Swift `6.0+` (macOS 13+ or Linux)

## Installation

Add `mcp-kit-swift` to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/Helms-AI/mcp-kit-swift.git", from: "0.1.0")
]
```

## Quick Start

```swift
import MCPKit

struct PingInput: Decodable, Sendable {
    let message: String?
}

struct PingOutput: Encodable, Sendable {
    let reply: String
}

let registry = CommandRegistry<Void>(toolPrefix: "demo")
try registry.register(
    CommandSpec<PingInput, PingOutput, Void>(
        id: "ping",
        mcpName: "demo_ping",
        cliPath: ["ping"],
        title: "Ping",
        description: "Echo a ping message.",
        access: .read,
        inputSchema: [
            "type": .string("object"),
            "properties": .object(["message": .object(["type": .string("string")])]),
        ]
    ) { input, _ in
        PingOutput(reply: input.message ?? "pong")
    }
)
try registry.verifyParity(strict: true)

// Run via CLI
let cliResult = await CLIDispatcher.dispatch(
    registry: registry,
    arguments: ["ping", "--message", "hello"],
    userContext: ()
)

// Or run as MCP stdio server
let server = MCPServer(
    registry: registry,
    config: MCPServerConfig(name: "demo-mcp", version: "0.1.0")
)
try await server.serveStdio(userContext: ())
```

## Development

```bash
swift build
swift test --enable-code-coverage
```

## License

MIT — see [LICENSE](./LICENSE).
