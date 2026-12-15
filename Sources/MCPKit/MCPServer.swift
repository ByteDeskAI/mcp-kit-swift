public import Foundation

/// Framing selection for MCP stdio JSON-RPC transport.
public enum MCPFramingMode: String, Sendable, Equatable {
    case auto
    case contentLength = "content-length"
    case ndjson
}

/// Concrete framing detected or chosen for a single frame.
public enum MCPDetectedFraming: String, Sendable, Equatable {
    case contentLength = "content-length"
    case ndjson
}

/// Configuration for `MCPServer`.
public struct MCPServerConfig: Sendable {
    public let name: String
    public let version: String
    public let protocolVersion: String
    public let readOnly: Bool
    public let framing: MCPFramingMode
    public let compaction: CompactionBudget?
    public let auditWriter: (any AuditWriter)?
    public let actor: String?

    public init(
        name: String,
        version: String,
        protocolVersion: String = "2025-11-25",
        readOnly: Bool = false,
        framing: MCPFramingMode = .auto,
        compaction: CompactionBudget? = nil,
        auditWriter: (any AuditWriter)? = nil,
        actor: String? = nil
    ) {
        self.name = name
        self.version = version
        self.protocolVersion = protocolVersion
        self.readOnly = readOnly
        self.framing = framing
        self.compaction = compaction
        self.auditWriter = auditWriter
        self.actor = actor
    }
}

/// Transport port for reading and writing framed JSON-RPC 2.0 messages.
public protocol MCPTransport: Sendable {
    func readFrame() async throws -> (JSONObject, MCPDetectedFraming)?
    func writeFrame(_ payload: JSONObject, framing: MCPDetectedFraming) async throws
}

/// Dual-framing JSON-RPC 2.0 codec supporting both `Content-Length` headers and NDJSON lines.
public enum MCPFrameCodec {
    public static func encodeFrame(_ payload: JSONObject, framing: MCPDetectedFraming) throws -> Data {
        let body = try payload.canonicalJSONData()
        switch framing {
        case .ndjson:
            var data = body
            data.append(0x0A)
            return data
        case .contentLength:
            let header = "Content-Length: \(body.count)\r\n\r\n"
            var data = Data(header.utf8)
            data.append(body)
            return data
        }
    }

    /// Decode a single frame from an in-memory buffer, returning the parsed object, framing, and bytes consumed.
    public static func decodeNextFrame(from buffer: Data) throws -> (JSONObject, MCPDetectedFraming, Int)? {
        var offset = 0
        while offset < buffer.count {
            let byte = buffer[buffer.startIndex + offset]
            if byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A {
                offset += 1
            } else {
                break
            }
        }
        guard offset < buffer.count else { return nil }

        let firstByte = buffer[buffer.startIndex + offset]
        if firstByte == UInt8(ascii: "{") {
            guard let nlIndex = buffer[(buffer.startIndex + offset)...].firstIndex(of: 0x0A) else {
                // Allow single NDJSON object without trailing newline if complete JSON
                let slice = buffer[(buffer.startIndex + offset)...]
                guard let decoded = try? JSONDecoder().decode(JSONValue.self, from: slice),
                      let obj = decoded.objectValue
                else {
                    return nil
                }
                return (obj, .ndjson, buffer.count)
            }
            let slice = buffer[(buffer.startIndex + offset)..<nlIndex]
            let decoded: JSONValue
            do {
                decoded = try JSONDecoder().decode(JSONValue.self, from: slice)
            } catch {
                throw KitError(code: .validationError, message: "Invalid NDJSON frame: \(error.localizedDescription)")
            }
            guard let obj = decoded.objectValue else {
                throw KitError(code: .validationError, message: "NDJSON frame must be a JSON object")
            }
            let consumed = buffer.distance(from: buffer.startIndex, to: nlIndex) + 1
            return (obj, .ndjson, consumed)
        }

        // Content-Length header framing
        let remaining = buffer[(buffer.startIndex + offset)...]
        let sepCRLF = Data([0x0D, 0x0A, 0x0D, 0x0A])
        let sepLF = Data([0x0A, 0x0A])

        let headerEndRange: Range<Data.Index>
        if let range = remaining.range(of: sepCRLF) {
            headerEndRange = range
        } else if let range = remaining.range(of: sepLF) {
            headerEndRange = range
        } else {
            return nil
        }

        let headerData = remaining[remaining.startIndex..<headerEndRange.lowerBound]
        guard let headerString = String(data: headerData, encoding: .ascii) else {
            throw KitError(code: .validationError, message: "Non-ASCII header in Content-Length frame")
        }

        var contentLength: Int?
        for rawLine in headerString.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            guard let colon = line.firstIndex(of: ":") else {
                throw KitError(code: .validationError, message: "Malformed frame header: \(line)")
            }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key == "content-length" {
                guard let parsedLen = Int(val), parsedLen >= 0 else {
                    throw KitError(code: .validationError, message: "Invalid Content-Length value: \(val)")
                }
                contentLength = parsedLen
            }
        }

        guard let length = contentLength else {
            throw KitError(code: .validationError, message: "Missing Content-Length header")
        }

        let bodyStart = headerEndRange.upperBound
        let available = buffer.distance(from: bodyStart, to: buffer.endIndex)
        guard available >= length else {
            return nil
        }

        let bodyEnd = buffer.index(bodyStart, offsetBy: length)
        let bodyData = buffer[bodyStart..<bodyEnd]
        let decoded: JSONValue
        do {
            decoded = try JSONDecoder().decode(JSONValue.self, from: bodyData)
        } catch {
            throw KitError(code: .validationError, message: "Invalid Content-Length JSON body: \(error.localizedDescription)")
        }
        guard let obj = decoded.objectValue else {
            throw KitError(code: .validationError, message: "JSON-RPC frame body must be a JSON object")
        }
        let consumed = buffer.distance(from: buffer.startIndex, to: bodyEnd)
        return (obj, .contentLength, consumed)
    }
}

/// Standard I/O MCP transport (reads `stdin`, writes framed JSON-RPC to `stdout`).
public actor StdioMCPTransport: MCPTransport {
    private let input: FileHandle
    private let output: FileHandle
    private var buffer = Data()
    private var eofReached = false

    public init(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) {
        self.input = input
        self.output = output
    }

    public func readFrame() async throws -> (JSONObject, MCPDetectedFraming)? {
        while true {
            if let (frame, framing, consumed) = try MCPFrameCodec.decodeNextFrame(from: buffer) {
                buffer.removeFirst(consumed)
                return (frame, framing)
            }
            if eofReached {
                return nil
            }
            let chunk = input.availableData
            if chunk.isEmpty {
                eofReached = true
                if buffer.trimmingWhitespace().isEmpty {
                    return nil
                }
                if let (frame, framing, consumed) = try MCPFrameCodec.decodeNextFrame(from: buffer) {
                    buffer.removeFirst(consumed)
                    return (frame, framing)
                }
                throw KitError(code: .validationError, message: "Unexpected EOF with incomplete JSON-RPC frame")
            }
            buffer.append(chunk)
        }
    }

    public func writeFrame(_ payload: JSONObject, framing: MCPDetectedFraming) async throws {
        let encoded = try MCPFrameCodec.encodeFrame(payload, framing: framing)
        try output.write(contentsOf: encoded)
    }
}

private extension Data {
    func trimmingWhitespace() -> Data {
        var start = startIndex
        while start < endIndex && (self[start] == 0x20 || self[start] == 0x09 || self[start] == 0x0D || self[start] == 0x0A) {
            start = index(after: start)
        }
        return self[start..<endIndex]
    }
}

/// Zero-dependency MCP JSON-RPC 2.0 server backed by `CommandRegistry`.
public final class MCPServer<UserContext: Sendable>: Sendable {
    public static var jsonRPCVersion: String { "2.0" }
    public static var errParseError: Int64 { -32700 }
    public static var errInvalidRequest: Int64 { -32600 }
    public static var errMethodNotFound: Int64 { -32601 }
    public static var errInvalidParams: Int64 { -32602 }
    public static var errInternalError: Int64 { -32603 }

    public let registry: CommandRegistry<UserContext>
    public let config: MCPServerConfig

    public init(registry: CommandRegistry<UserContext>, config: MCPServerConfig) {
        self.registry = registry
        self.config = config
    }

    /// Process a single JSON-RPC 2.0 request or notification message.
    /// Returns `nil` for notifications (messages without an `id`).
    public func handleMessage(
        _ message: JSONObject,
        userContext: UserContext,
        headers: [String: String] = [:]
    ) async -> JSONObject? {
        let hasID = message.keys.contains("id")
        let reqID: JSONValue = message["id"] ?? .null

        if hasID {
            switch reqID {
            case .null, .string, .int:
                break
            default:
                return errorResponse(id: .null, code: Self.errInvalidRequest, message: "JSON-RPC id must be string, integer, or null")
            }
        }

        guard message["jsonrpc"]?.stringValue == Self.jsonRPCVersion else {
            return hasID ? errorResponse(id: reqID, code: Self.errInvalidRequest, message: "jsonrpc must be '2.0'") : nil
        }

        guard let method = message["method"]?.stringValue, !method.isEmpty else {
            return hasID ? errorResponse(id: reqID, code: Self.errInvalidRequest, message: "method must be a non-empty string") : nil
        }

        // Notifications expect no response.
        if !hasID {
            return nil
        }

        let effectiveReadOnly = config.readOnly || isReadOnlyHeader(headers)
        let requestID = extractRequestID(headers)

        switch method {
        case "initialize":
            let result: JSONObject = [
                "protocolVersion": .string(config.protocolVersion),
                "capabilities": .object([
                    "tools": .object(["listChanged": .bool(false)]),
                ]),
                "serverInfo": .object([
                    "name": .string(config.name),
                    "version": .string(config.version),
                ]),
            ]
            return resultResponse(id: reqID, result: result)

        case "ping":
            return resultResponse(id: reqID, result: [:])

        case "tools/list":
            let tools: [JSONValue] = registry.list(readOnly: effectiveReadOnly).map { meta in
                let desc = meta.effectiveDescription(readOnly: effectiveReadOnly)
                var toolObj: JSONObject = [
                    "name": .string(meta.mcpName),
                    "title": .string(meta.title),
                    "description": .string(desc),
                    "inputSchema": .object(meta.inputSchema),
                    "annotations": .object([
                        "readOnlyHint": .bool(meta.access.isReadOnly),
                        "destructiveHint": .bool(meta.access.isDestructive),
                        "idempotentHint": .bool(meta.idempotent),
                    ]),
                    "_meta": .object([
                        KitHeaders.readOnly: .bool(meta.access.isReadOnly),
                    ]),
                ]
                if let outputSchema = meta.outputSchema {
                    toolObj["outputSchema"] = .object(outputSchema)
                }
                return .object(toolObj)
            }
            return resultResponse(id: reqID, result: ["tools": .array(tools)])

        case "tools/call":
            guard let params = message["params"]?.objectValue,
                  let toolName = params["name"]?.stringValue,
                  !toolName.isEmpty
            else {
                return errorResponse(id: reqID, code: Self.errInvalidParams, message: "tools/call requires params.name")
            }

            let rawArgs: JSONObject
            if let argsVal = params["arguments"] {
                guard let obj = argsVal.objectValue else {
                    return errorResponse(id: reqID, code: Self.errInvalidParams, message: "params.arguments must be an object")
                }
                rawArgs = obj
            } else {
                rawArgs = [:]
            }

            guard let meta = registry.find(byMCPName: toolName) else {
                return errorResponse(id: reqID, code: Self.errInvalidParams, message: "Unknown tool '\(toolName)'")
            }

            let ctx = CommandContext(
                user: userContext,
                requestID: requestID,
                readOnly: effectiveReadOnly,
                surface: .mcp,
                actor: config.actor
            )

            do {
                let output = try await registry.invoke(
                    id: meta.id,
                    rawInput: rawArgs,
                    context: ctx,
                    auditWriter: config.auditWriter
                )
                let rawText = try output.canonicalJSONString()
                let finalText: String
                if let compaction = config.compaction {
                    finalText = compactText(rawText, budget: compaction).text
                } else {
                    finalText = rawText
                }

                var callResult: JSONObject = [
                    "content": .array([
                        .object([
                            "type": .string("text"),
                            "text": .string(finalText),
                        ]),
                    ]),
                    "isError": .bool(false),
                ]
                if case .object = output {
                    callResult["structuredContent"] = output
                }
                return resultResponse(id: reqID, result: callResult)
            } catch {
                let kitErr = toKitError(error)
                let errJSON = (try? JSONValue.from(kitErr.toPayload()).canonicalJSONString()) ?? kitErr.message
                let callResult: JSONObject = [
                    "content": .array([
                        .object([
                            "type": .string("text"),
                            "text": .string(errJSON),
                        ]),
                    ]),
                    "isError": .bool(true),
                ]
                return resultResponse(id: reqID, result: callResult)
            }

        default:
            return errorResponse(id: reqID, code: Self.errMethodNotFound, message: "Method not found: \(method)")
        }
    }

    /// Run the server loop against any `MCPTransport` until EOF.
    public func serve(transport: any MCPTransport, userContext: UserContext) async throws {
        while let (message, detectedFraming) = try await transport.readFrame() {
            if let response = await handleMessage(message, userContext: userContext) {
                let outFraming: MCPDetectedFraming
                switch config.framing {
                case .auto:
                    outFraming = detectedFraming
                case .contentLength:
                    outFraming = .contentLength
                case .ndjson:
                    outFraming = .ndjson
                }
                try await transport.writeFrame(response, framing: outFraming)
            }
        }
    }

    /// Convenience entrypoint serving over `stdin`/`stdout`.
    public func serveStdio(userContext: UserContext) async throws {
        let transport = StdioMCPTransport()
        try await serve(transport: transport, userContext: userContext)
    }

    private func resultResponse(id: JSONValue, result: JSONObject) -> JSONObject {
        [
            "jsonrpc": .string(Self.jsonRPCVersion),
            "id": id,
            "result": .object(result),
        ]
    }

    private func errorResponse(id: JSONValue, code: Int64, message: String) -> JSONObject {
        [
            "jsonrpc": .string(Self.jsonRPCVersion),
            "id": id,
            "error": .object([
                "code": .int(code),
                "message": .string(message),
            ]),
        ]
    }
}
