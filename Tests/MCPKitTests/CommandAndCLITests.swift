import Foundation
import Testing
@testable import MCPKit

private struct DemoCtx: Sendable {
    let env: String
}

private struct EchoIn: Decodable, Sendable {
    let message: String
    let count: Int?
    let verbose: Bool?
    let ratio: Double?
    let tags: [String]?
}

private struct EchoOut: Encodable, Sendable, Equatable {
    let message: String
    let env: String
    let count: Int
    let verbose: Bool
}

private struct WriteIn: Decodable, Sendable {
    let name: String
}

private struct WriteOut: Encodable, Sendable {
    let created: String
}

@Suite("CommandRegistry and CLIDispatcher")
struct CommandAndCLITests {
    private func makeRegistry() throws -> CommandRegistry<DemoCtx> {
        let reg = CommandRegistry<DemoCtx>(toolPrefix: "demo")
        try reg.register(
            CommandSpec<EchoIn, EchoOut, DemoCtx>(
                id: "echo.run",
                mcpName: "demo_echo",
                cliPath: ["echo", "run"],
                title: "Echo",
                description: "Echo a message.",
                readOnlyDescription: "Echo a message (read-only).",
                access: .read,
                idempotent: true,
                inputSchema: [
                    "type": .string("object"),
                    "properties": .object([
                        "message": .object(["type": .string("string")]),
                        "count": .object(["type": .string("integer")]),
                        "verbose": .object(["type": .string("boolean")]),
                        "ratio": .object(["type": .string("number")]),
                        "tags": .object(["type": .string("array")]),
                    ]),
                    "required": .array([.string("message")]),
                ]
            ) { input, ctx in
                EchoOut(
                    message: input.message,
                    env: ctx.user.env,
                    count: input.count ?? 1,
                    verbose: input.verbose ?? false
                )
            }
        )
        try reg.register(
            CommandSpec<WriteIn, WriteOut, DemoCtx>(
                id: "item.create",
                mcpName: "demo_create",
                cliPath: ["item", "create"],
                title: "Create Item",
                description: "[WRITE] Create a new item.",
                access: .write,
                inputSchema: [
                    "type": .string("object"),
                    "properties": .object([
                        "name": .object(["type": .string("string")]),
                    ]),
                    "required": .array([.string("name")]),
                ]
            ) { input, _ in
                WriteOut(created: input.name)
            }
        )
        return reg
    }

    @Test("Registry parity, lookups, duplicates, and validation")
    func registryInvariants() throws {
        let empty = CommandRegistry<DemoCtx>(toolPrefix: "demo")
        #expect(throws: KitError.self) {
            try empty.verifyParity(strict: true)
        }
        try empty.verifyParity(strict: false)

        let reg = try makeRegistry()
        try reg.verifyParity(strict: true)
        #expect(reg.list(readOnly: false).count == 2)
        #expect(reg.list(readOnly: true).count == 1)
        #expect(reg.find(byID: "echo.run")?.mcpName == "demo_echo")
        #expect(reg.find(byMCPName: "demo_create")?.id == "item.create")
        #expect(reg.find(byCLIPath: ["echo", "run"])?.id == "echo.run")
        #expect(reg.find(byMCPName: "missing") == nil)
        #expect(reg.find(byCLIPath: ["missing"]) == nil)

        // Duplicate ID
        #expect(throws: KitError.self) {
            try reg.register(
                CommandSpec<WriteIn, WriteOut, DemoCtx>(
                    id: "item.create",
                    mcpName: "demo_create_2",
                    cliPath: ["item", "create2"],
                    description: "[WRITE] dup",
                    access: .write
                ) { input, _ in WriteOut(created: input.name) }
            )
        }
        // Duplicate MCP name
        #expect(throws: KitError.self) {
            try reg.register(
                CommandSpec<WriteIn, WriteOut, DemoCtx>(
                    id: "item.create2",
                    mcpName: "demo_create",
                    cliPath: ["item", "create2"],
                    description: "[WRITE] dup",
                    access: .write
                ) { input, _ in WriteOut(created: input.name) }
            )
        }
        // Duplicate CLI path
        #expect(throws: KitError.self) {
            try reg.register(
                CommandSpec<WriteIn, WriteOut, DemoCtx>(
                    id: "item.create2",
                    mcpName: "demo_create_2",
                    cliPath: ["item", "create"],
                    description: "[WRITE] dup",
                    access: .write
                ) { input, _ in WriteOut(created: input.name) }
            )
        }
        // Empty ID / CLI path
        #expect(throws: KitError.self) {
            try reg.register(
                CommandSpec<WriteIn, WriteOut, DemoCtx>(
                    id: "",
                    mcpName: "demo_x",
                    cliPath: ["x"],
                    description: "x",
                    access: .read
                ) { input, _ in WriteOut(created: input.name) }
            )
        }
        #expect(throws: KitError.self) {
            try reg.register(
                CommandSpec<WriteIn, WriteOut, DemoCtx>(
                    id: "x",
                    mcpName: "demo_x",
                    cliPath: [],
                    description: "x",
                    access: .read
                ) { input, _ in WriteOut(created: input.name) }
            )
        }
    }

    @Test("CLIDispatcher routes commands, coerces flags, supports --json, help, read-only, and audit")
    func cliDispatcherEndToEnd() async throws {
        let reg = try makeRegistry()
        let audit = MemoryAuditWriter()
        let userCtx = DemoCtx(env: "prod")

        // Top-level help
        let help = await CLIDispatcher.dispatch(registry: reg, arguments: ["--help"], userContext: userCtx)
        #expect(help.exitCode == 0)
        #expect(help.stdout.contains("echo run"))
        #expect(help.stdout.contains("item create"))

        // Subcommand help in read-only mode swaps description
        let subHelp = await CLIDispatcher.dispatch(
            registry: reg,
            arguments: ["echo", "run", "--help"],
            userContext: userCtx,
            options: CLIOptions(readOnly: true)
        )
        #expect(subHelp.exitCode == 0)
        #expect(subHelp.stdout.contains("(read-only)"))

        // Flag parsing (--key value, --key=value, boolean, integer, number, array)
        let runRes = await CLIDispatcher.dispatch(
            registry: reg,
            arguments: ["echo", "run", "--message", "hi", "--count=3", "--verbose", "--ratio", "1.5", "--tags", "[\"a\"]"],
            userContext: userCtx
        )
        #expect(runRes.exitCode == 0)
        #expect(runRes.data?.objectValue?["count"] == .int(3))
        #expect(runRes.data?.objectValue?["verbose"] == .bool(true))
        #expect(runRes.data?.objectValue?["env"] == .string("prod"))

        // --no-verbose & --json
        let jsonRes = await CLIDispatcher.dispatch(
            registry: reg,
            arguments: ["echo", "run", "--json", "{\"message\":\"via-json\"}", "--no-verbose"],
            userContext: userCtx
        )
        #expect(jsonRes.exitCode == 0)
        #expect(jsonRes.data?.objectValue?["message"] == .string("via-json"))
        #expect(jsonRes.data?.objectValue?["verbose"] == .bool(false))

        // Write command succeeds and emits audit event
        let writeOk = await CLIDispatcher.dispatch(
            registry: reg,
            arguments: ["item", "create", "--name", "alpha"],
            userContext: userCtx,
            options: CLIOptions(requestID: "req-cli-1", actor: "ryan", auditWriter: audit)
        )
        #expect(writeOk.exitCode == 0)
        #expect(writeOk.data?.objectValue?["created"] == .string("alpha"))

        // Write command blocked in read-only mode & audited as failure
        let writeBlocked = await CLIDispatcher.dispatch(
            registry: reg,
            arguments: ["item", "create", "--name", "beta"],
            userContext: userCtx,
            options: CLIOptions(readOnly: true, requestID: "req-cli-2", auditWriter: audit)
        )
        #expect(writeBlocked.exitCode == 1)
        #expect(writeBlocked.stderr.contains("READ_ONLY_VIOLATION"))

        let events = await audit.events()
        #expect(events.count == 2)
        #expect(events[0].ok && events[0].requestID == "req-cli-1")
        #expect(!events[1].ok && events[1].errorCode == .readOnlyViolation)

        // Unknown command, bad --json, missing required field, unexpected positional
        let unknown = await CLIDispatcher.dispatch(registry: reg, arguments: ["nope"], userContext: userCtx)
        #expect(unknown.exitCode == 1)
        #expect(unknown.stderr.contains("NOT_FOUND"))

        let badJson = await CLIDispatcher.dispatch(registry: reg, arguments: ["echo", "run", "--json", "not-json"], userContext: userCtx)
        #expect(badJson.exitCode == 2)

        let badPos = await CLIDispatcher.dispatch(registry: reg, arguments: ["echo", "run", "stray"], userContext: userCtx)
        #expect(badPos.exitCode == 2)

        let missingField = await CLIDispatcher.dispatch(registry: reg, arguments: ["echo", "run"], userContext: userCtx)
        #expect(missingField.exitCode == 1)
        #expect(missingField.stderr.contains("VALIDATION_ERROR"))
    }
}
