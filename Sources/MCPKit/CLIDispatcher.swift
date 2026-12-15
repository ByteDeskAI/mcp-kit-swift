import Foundation

/// Options for executing a command through `CLIDispatcher`.
public struct CLIOptions: Sendable {
    public let readOnly: Bool
    public let requestID: String?
    public let actor: String?
    public let auditWriter: (any AuditWriter)?

    public init(
        readOnly: Bool = false,
        requestID: String? = nil,
        actor: String? = nil,
        auditWriter: (any AuditWriter)? = nil
    ) {
        self.readOnly = readOnly
        self.requestID = requestID
        self.actor = actor
        self.auditWriter = auditWriter
    }
}

/// Structured output of a CLI dispatch call.
public struct CLIResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let data: JSONValue?

    public init(exitCode: Int32, stdout: String, stderr: String, data: JSONValue? = nil) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.data = data
    }
}

/// In-process CLI dispatcher sharing the exact same `CommandRegistry` as `MCPServer`.
public enum CLIDispatcher {
    public static func dispatch<UserContext: Sendable>(
        registry: CommandRegistry<UserContext>,
        arguments: [String],
        userContext: UserContext,
        options: CLIOptions = CLIOptions()
    ) async -> CLIResult {
        if arguments.isEmpty || arguments == ["--help"] || arguments == ["-h"] || arguments == ["help"] {
            return CLIResult(
                exitCode: 0,
                stdout: renderHelp(registry: registry, readOnly: options.readOnly),
                stderr: ""
            )
        }

        // Longest-prefix match against registered CLI paths.
        var matched: RegisteredCommandMetadata?
        var matchedLength = 0
        for count in stride(from: arguments.count, through: 1, by: -1) {
            let prefix = Array(arguments[0..<count])
            if prefix.contains(where: { $0.hasPrefix("-") }) {
                continue
            }
            if let candidate = registry.find(byCLIPath: prefix) {
                matched = candidate
                matchedLength = count
                break
            }
        }

        guard let command = matched else {
            let payload = KitError(
                code: .notFound,
                message: "Unknown CLI command: \(arguments.joined(separator: " "))"
            ).toPayload()
            let errText = (try? JSONValue.from(payload).canonicalJSONString()) ?? payload.message
            return CLIResult(exitCode: 1, stdout: "", stderr: errText + "\n")
        }

        let flagArgs = Array(arguments[matchedLength...])
        if flagArgs == ["--help"] || flagArgs == ["-h"] {
            let helpText = "\(command.cliCommandString) — \(command.effectiveDescription(readOnly: options.readOnly))\n"
            return CLIResult(exitCode: 0, stdout: helpText, stderr: "")
        }

        let parsedInput: JSONObject
        do {
            parsedInput = try parseFlags(flagArgs, schema: command.inputSchema)
        } catch {
            let kitErr = toKitError(error)
            let errText = (try? JSONValue.from(kitErr.toPayload()).canonicalJSONString()) ?? kitErr.message
            return CLIResult(exitCode: 2, stdout: "", stderr: errText + "\n")
        }

        let ctx = CommandContext(
            user: userContext,
            requestID: options.requestID ?? UUID().uuidString.lowercased(),
            readOnly: options.readOnly,
            surface: .cli,
            actor: options.actor
        )

        do {
            let output = try await registry.invoke(
                id: command.id,
                rawInput: parsedInput,
                context: ctx,
                auditWriter: options.auditWriter
            )
            let jsonText = try output.canonicalJSONString()
            return CLIResult(exitCode: 0, stdout: jsonText + "\n", stderr: "", data: output)
        } catch {
            let kitErr = toKitError(error)
            let errText = (try? JSONValue.from(kitErr.toPayload()).canonicalJSONString()) ?? kitErr.message
            return CLIResult(exitCode: 1, stdout: "", stderr: errText + "\n")
        }
    }

    private static func renderHelp<UserContext: Sendable>(
        registry: CommandRegistry<UserContext>,
        readOnly: Bool
    ) -> String {
        let commands = registry.list(readOnly: readOnly)
        var lines = ["Available commands:"]
        for cmd in commands {
            lines.append("  \(cmd.cliCommandString)\t\(cmd.effectiveDescription(readOnly: readOnly))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func parseFlags(_ args: [String], schema: JSONObject) throws -> JSONObject {
        var result: JSONObject = [:]
        let properties = schema["properties"]?.objectValue ?? [:]

        var index = 0
        while index < args.count {
            let token = args[index]
            if token == "--json" || token == "--input-json" {
                guard index + 1 < args.count else {
                    throw KitError(code: .validationError, message: "\(token) requires a JSON object argument")
                }
                let raw = args[index + 1]
                guard let data = raw.data(using: .utf8),
                      let parsed = try? JSONDecoder().decode(JSONValue.self, from: data),
                      let obj = parsed.objectValue
                else {
                    throw KitError(code: .validationError, message: "\(token) must be a valid JSON object")
                }
                for (k, v) in obj {
                    result[k] = v
                }
                index += 2
                continue
            }

            guard token.hasPrefix("--") else {
                throw KitError(code: .validationError, message: "Unexpected positional argument '\(token)'")
            }

            let body = String(token.dropFirst(2))
            if let eqIdx = body.firstIndex(of: "=") {
                let rawKey = String(body[..<eqIdx])
                let rawVal = String(body[body.index(after: eqIdx)...])
                let key = resolveSchemaKey(rawKey, properties: properties)
                result[key] = coerceFlagValue(rawVal, propertySchema: properties[key]?.objectValue)
                index += 1
                continue
            }

            if body.hasPrefix("no-") {
                let rawKey = String(body.dropFirst(3))
                let key = resolveSchemaKey(rawKey, properties: properties)
                result[key] = .bool(false)
                index += 1
                continue
            }

            let key = resolveSchemaKey(body, properties: properties)
            let propType = properties[key]?.objectValue?["type"]?.stringValue
            if propType == "boolean" {
                result[key] = .bool(true)
                index += 1
            } else if index + 1 < args.count && !args[index + 1].hasPrefix("--") {
                result[key] = coerceFlagValue(args[index + 1], propertySchema: properties[key]?.objectValue)
                index += 2
            } else {
                result[key] = .bool(true)
                index += 1
            }
        }

        return result
    }

    private static func resolveSchemaKey(_ flagName: String, properties: JSONObject) -> String {
        if properties[flagName] != nil {
            return flagName
        }
        let camel = kebabToCamel(flagName)
        if properties[camel] != nil {
            return camel
        }
        let snake = flagName.replacingOccurrences(of: "-", with: "_")
        if properties[snake] != nil {
            return snake
        }
        return flagName
    }

    private static func kebabToCamel(_ value: String) -> String {
        let parts = value.split(separator: "-")
        guard let first = parts.first else { return value }
        return String(first) + parts.dropFirst().map { part in
            part.prefix(1).uppercased() + part.dropFirst()
        }.joined()
    }

    private static func coerceFlagValue(_ raw: String, propertySchema: JSONObject?) -> JSONValue {
        let expectedType = propertySchema?["type"]?.stringValue
        switch expectedType {
        case "integer":
            if let i = Int64(raw) { return .int(i) }
        case "number":
            if let d = Double(raw) { return .double(d) }
        case "boolean":
            let lower = raw.lowercased()
            if lower == "true" || lower == "1" { return .bool(true) }
            if lower == "false" || lower == "0" { return .bool(false) }
        case "array", "object":
            if let data = raw.data(using: .utf8),
               let parsed = try? JSONDecoder().decode(JSONValue.self, from: data)
            {
                return parsed
            }
        default:
            break
        }
        return .string(raw)
    }
}
