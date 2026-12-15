public import Foundation

/// Operation access level matching `OperationSpec v1` (`read` | `write` | `destructive`).
public enum OperationAccess: String, Sendable, Codable, Equatable, Hashable {
    case read
    case write
    case destructive

    public var isReadOnly: Bool {
        self == .read
    }

    public var isDestructive: Bool {
        self == .destructive
    }
}

/// Execution surface that triggered a command.
public enum ExecutionSurface: String, Sendable, Codable, Equatable, Hashable {
    case cli
    case mcp
    case inProcess = "in_process"
}

/// Per-invocation execution context passed into every command handler.
public struct CommandContext<UserContext: Sendable>: Sendable {
    public let user: UserContext
    public let requestID: String
    public let readOnly: Bool
    public let surface: ExecutionSurface
    public let actor: String?

    public init(
        user: UserContext,
        requestID: String = UUID().uuidString.lowercased(),
        readOnly: Bool = false,
        surface: ExecutionSurface = .inProcess,
        actor: String? = nil
    ) {
        self.user = user
        self.requestID = requestID
        self.readOnly = readOnly
        self.surface = surface
        self.actor = actor
    }
}

/// Strongly typed dual-surface (`MCP / CLI -> API`) operation specification.
public struct CommandSpec<
    Input: Decodable & Sendable,
    Output: Encodable & Sendable,
    UserContext: Sendable
>: Sendable {
    public typealias Handler = @Sendable (Input, CommandContext<UserContext>) async throws -> Output

    public let id: String
    public let mcpName: String
    public let cliPath: [String]
    public let title: String
    public let description: String
    public let readOnlyDescription: String?
    public let access: OperationAccess
    public let idempotent: Bool
    public let audit: Bool
    public let inputSchema: JSONObject
    public let outputSchema: JSONObject?
    public let handler: Handler

    public init(
        id: String,
        mcpName: String,
        cliPath: [String],
        title: String? = nil,
        description: String,
        readOnlyDescription: String? = nil,
        access: OperationAccess = .read,
        idempotent: Bool = false,
        audit: Bool? = nil,
        inputSchema: JSONObject = [
            "type": .string("object"),
            "properties": .object([:]),
        ],
        outputSchema: JSONObject? = nil,
        handler: @escaping Handler
    ) {
        self.id = id
        self.mcpName = mcpName
        self.cliPath = cliPath
        self.title = title ?? mcpName
        self.description = description
        self.readOnlyDescription = readOnlyDescription
        self.access = access
        self.idempotent = idempotent
        self.audit = audit ?? !access.isReadOnly
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.handler = handler
    }
}

/// Type-erased metadata for a registered command (safe for listing and parity inspection).
public struct RegisteredCommandMetadata: Sendable, Equatable {
    public let id: String
    public let mcpName: String
    public let cliPath: [String]
    public let title: String
    public let description: String
    public let readOnlyDescription: String?
    public let access: OperationAccess
    public let idempotent: Bool
    public let audit: Bool
    public let inputSchema: JSONObject
    public let outputSchema: JSONObject?

    public var cliCommandString: String {
        cliPath.joined(separator: " ")
    }

    public func effectiveDescription(readOnly: Bool) -> String {
        if readOnly, let readOnlyDescription, !readOnlyDescription.isEmpty {
            return readOnlyDescription
        }
        return description
    }
}

private struct ErasedCommand<UserContext: Sendable>: Sendable {
    let metadata: RegisteredCommandMetadata
    let invokeRaw: @Sendable (JSONObject, CommandContext<UserContext>) async throws -> JSONValue
}

/// Thread-safe dual-surface command registry enforcing CLI <-> MCP parity and startup invariants.
public final class CommandRegistry<UserContext: Sendable>: @unchecked Sendable {
    public let toolPrefix: String

    private let lock = NSLock()
    private var orderedIDs: [String] = []
    private var byID: [String: ErasedCommand<UserContext>] = [:]
    private var byMCPName: [String: String] = [:]
    private var byCLIKey: [String: String] = [:]

    public init(toolPrefix: String = "") {
        self.toolPrefix = toolPrefix
    }

    /// Register a strongly typed `CommandSpec`. Validates prefix, `[WRITE]`, and uniqueness invariants.
    public func register<Input: Decodable & Sendable, Output: Encodable & Sendable>(
        _ spec: CommandSpec<Input, Output, UserContext>
    ) throws {
        guard !spec.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw KitError(code: .configError, message: "Command id must be non-empty")
        }
        guard !spec.cliPath.isEmpty, spec.cliPath.allSatisfy({ !$0.isEmpty }) else {
            throw KitError(code: .configError, message: "Command '\(spec.id)' must declare a non-empty cliPath")
        }

        try validateToolInvariants(
            toolPrefix: toolPrefix,
            mcpName: spec.mcpName,
            description: spec.description,
            readOnly: spec.access.isReadOnly
        )

        let metadata = RegisteredCommandMetadata(
            id: spec.id,
            mcpName: spec.mcpName,
            cliPath: spec.cliPath,
            title: spec.title,
            description: spec.description,
            readOnlyDescription: spec.readOnlyDescription,
            access: spec.access,
            idempotent: spec.idempotent,
            audit: spec.audit,
            inputSchema: spec.inputSchema,
            outputSchema: spec.outputSchema
        )

        let erased = ErasedCommand<UserContext>(metadata: metadata) { rawInput, context in
            let decoded: Input
            do {
                decoded = try JSONValue.object(rawInput).decode(Input.self)
            } catch {
                throw KitError(
                    code: .validationError,
                    message: "Invalid input for '\(spec.id)': \(error.localizedDescription)"
                )
            }
            let output = try await spec.handler(decoded, context)
            return try JSONValue.from(output)
        }

        let cliKey = metadata.cliCommandString

        lock.lock()
        defer { lock.unlock() }

        if byID[spec.id] != nil {
            throw KitError(code: .conflict, message: "Duplicate command id '\(spec.id)'")
        }
        if byMCPName[spec.mcpName] != nil {
            throw KitError(code: .conflict, message: "Duplicate MCP tool name '\(spec.mcpName)'")
        }
        if byCLIKey[cliKey] != nil {
            throw KitError(code: .conflict, message: "Duplicate CLI path '\(cliKey)'")
        }

        orderedIDs.append(spec.id)
        byID[spec.id] = erased
        byMCPName[spec.mcpName] = spec.id
        byCLIKey[cliKey] = spec.id
    }

    /// Return all registered commands in registration order, optionally filtered for read-only mode.
    public func list(readOnly: Bool = false) -> [RegisteredCommandMetadata] {
        lock.lock()
        let snapshot = orderedIDs.compactMap { byID[$0]?.metadata }
        lock.unlock()
        if readOnly {
            return snapshot.filter { $0.access.isReadOnly }
        }
        return snapshot
    }

    public func find(byID id: String) -> RegisteredCommandMetadata? {
        lock.lock()
        defer { lock.unlock() }
        return byID[id]?.metadata
    }

    public func find(byMCPName name: String) -> RegisteredCommandMetadata? {
        lock.lock()
        defer { lock.unlock() }
        guard let id = byMCPName[name] else { return nil }
        return byID[id]?.metadata
    }

    public func find(byCLIPath path: [String]) -> RegisteredCommandMetadata? {
        let key = path.joined(separator: " ")
        lock.lock()
        defer { lock.unlock() }
        guard let id = byCLIKey[key] else { return nil }
        return byID[id]?.metadata
    }

    /// Verify 1:1 parity across all registered commands.
    public func verifyParity(strict: Bool = true) throws {
        let commands = list(readOnly: false)
        if strict && commands.isEmpty {
            throw KitError(code: .configError, message: "CommandRegistry has no registered commands")
        }
        for cmd in commands {
            try validateToolInvariants(
                toolPrefix: toolPrefix,
                mcpName: cmd.mcpName,
                description: cmd.description,
                readOnly: cmd.access.isReadOnly
            )
            if cmd.cliPath.isEmpty {
                throw KitError(code: .configError, message: "Command '\(cmd.id)' is missing a CLI path")
            }
        }
    }

    /// Execute a command by id through the unified read-only guard, validation, and audit pipeline.
    public func invoke(
        id: String,
        rawInput: JSONObject,
        context: CommandContext<UserContext>,
        auditWriter: (any AuditWriter)? = nil
    ) async throws -> JSONValue {
        let entry: ErasedCommand<UserContext>? = {
            lock.lock()
            defer { lock.unlock() }
            return byID[id]
        }()

        guard let entry else {
            throw KitError(code: .notFound, message: "Unknown command '\(id)'")
        }

        let start = Date()
        if context.readOnly && !entry.metadata.access.isReadOnly {
            let err = KitError(
                code: .readOnlyViolation,
                message: "Command '\(entry.metadata.mcpName)' is disabled in read-only mode"
            )
            await recordAuditIfNeeded(
                entry.metadata,
                context: context,
                auditWriter: auditWriter,
                ok: false,
                errorCode: err.code,
                startedAt: start
            )
            throw err
        }

        do {
            let result = try await entry.invokeRaw(rawInput, context)
            await recordAuditIfNeeded(
                entry.metadata,
                context: context,
                auditWriter: auditWriter,
                ok: true,
                errorCode: nil,
                startedAt: start
            )
            return result
        } catch {
            let kitErr = toKitError(error)
            await recordAuditIfNeeded(
                entry.metadata,
                context: context,
                auditWriter: auditWriter,
                ok: false,
                errorCode: kitErr.code,
                startedAt: start
            )
            throw kitErr
        }
    }

    private func recordAuditIfNeeded(
        _ meta: RegisteredCommandMetadata,
        context: CommandContext<UserContext>,
        auditWriter: (any AuditWriter)?,
        ok: Bool,
        errorCode: KitErrorCode?,
        startedAt: Date
    ) async {
        guard let auditWriter, meta.audit else { return }
        let durationMs = Date().timeIntervalSince(startedAt) * 1000.0
        let event = AuditEvent(
            requestID: context.requestID,
            commandID: meta.id,
            mcpName: meta.mcpName,
            surface: context.surface,
            access: meta.access,
            actor: context.actor,
            ok: ok,
            errorCode: errorCode,
            durationMs: (durationMs * 100).rounded() / 100
        )
        try? await auditWriter.record(event)
    }
}
