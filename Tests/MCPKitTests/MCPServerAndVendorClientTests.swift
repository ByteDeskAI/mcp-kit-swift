import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import MCPKit
import MCPKitTesting

private struct PingIn: Decodable, Sendable {
    let text: String
}

private struct PingOut: Encodable, Sendable {
    let echo: String
}

private struct MutateIn: Decodable, Sendable {
    let value: String
}

private struct MutateOut: Encodable, Sendable {
    let saved: String
}

private struct ApiPayload: Codable, Sendable, Equatable {
    let ok: Bool
    let value: String
}

@Suite("MCPServer, Framing, and VendorClient")
struct MCPServerAndVendorClientTests {
    private func makeServer(
        readOnly: Bool = false,
        compaction: CompactionBudget? = nil,
        audit: (any AuditWriter)? = nil
    ) throws -> MCPServer<Void> {
        let reg = CommandRegistry<Void>(toolPrefix: "demo")
        try reg.register(
            CommandSpec<PingIn, PingOut, Void>(
                id: "ping",
                mcpName: "demo_ping",
                cliPath: ["ping"],
                title: "Ping",
                description: "Echo text.",
                readOnlyDescription: "Echo text safely.",
                access: .read,
                idempotent: true,
                inputSchema: [
                    "type": .string("object"),
                    "properties": .object(["text": .object(["type": .string("string")])]),
                    "required": .array([.string("text")]),
                ],
                outputSchema: [
                    "type": .string("object"),
                    "properties": .object(["echo": .object(["type": .string("string")])]),
                ]
            ) { input, _ in
                PingOut(echo: input.text)
            }
        )
        try reg.register(
            CommandSpec<MutateIn, MutateOut, Void>(
                id: "save",
                mcpName: "demo_save",
                cliPath: ["save"],
                title: "Save",
                description: "[WRITE] Save value.",
                access: .write,
                inputSchema: [
                    "type": .string("object"),
                    "properties": .object(["value": .object(["type": .string("string")])]),
                    "required": .array([.string("value")]),
                ]
            ) { input, _ in
                MutateOut(saved: input.value)
            }
        )
        return MCPServer(
            registry: reg,
            config: MCPServerConfig(
                name: "demo-swift",
                version: "0.1.0",
                readOnly: readOnly,
                compaction: compaction,
                auditWriter: audit,
                actor: "tester"
            )
        )
    }

    @Test("MCPFrameCodec encodes and decodes both NDJSON and Content-Length frames")
    func frameCodecDualFraming() throws {
        let msg: JSONObject = ["jsonrpc": .string("2.0"), "id": .int(1), "method": .string("ping")]

        let ndjson = try MCPFrameCodec.encodeFrame(msg, framing: .ndjson)
        let decodedND = try #require(try MCPFrameCodec.decodeNextFrame(from: ndjson))
        #expect(decodedND.0 == msg)
        #expect(decodedND.1 == .ndjson)
        #expect(decodedND.2 == ndjson.count)

        let cl = try MCPFrameCodec.encodeFrame(msg, framing: .contentLength)
        let decodedCL = try #require(try MCPFrameCodec.decodeNextFrame(from: cl))
        #expect(decodedCL.0 == msg)
        #expect(decodedCL.1 == .contentLength)
        #expect(decodedCL.2 == cl.count)

        // Incomplete Content-Length returns nil
        #expect(try MCPFrameCodec.decodeNextFrame(from: cl.prefix(cl.count - 3)) == nil)

        // Invalid NDJSON throws
        #expect(throws: KitError.self) {
            _ = try MCPFrameCodec.decodeNextFrame(from: Data("{broken\n".utf8))
        }
        // Missing Content-Length throws
        #expect(throws: KitError.self) {
            _ = try MCPFrameCodec.decodeNextFrame(from: Data("X-Other: 1\r\n\r\n{}".utf8))
        }
        // Invalid Content-Length throws
        #expect(throws: KitError.self) {
            _ = try MCPFrameCodec.decodeNextFrame(from: Data("Content-Length: nope\r\n\r\n{}".utf8))
        }
    }

    @Test("MCPServer handles initialize, ping, tools/list, tools/call, read-only, errors, and compaction")
    func mcpServerLifecycle() async throws {
        let audit = MemoryAuditWriter()
        let server = try makeServer(compaction: CompactionBudget(maxBytes: 256), audit: audit)
        let client = InMemoryMCPClient(server: server, userContext: ())

        let initResp = await client.initialize()
        #expect(initResp["result"]?.objectValue?["serverInfo"]?.objectValue?["name"] == .string("demo-swift"))

        let pingResp = await client.ping()
        #expect(pingResp["error"] == nil)

        let listAll = await client.listTools()
        let tools = try #require(listAll["result"]?.objectValue?["tools"]?.arrayValue)
        #expect(tools.count == 2)

        // Read-only header strips write tools and swaps description
        let listRO = await client.listTools(headers: [KitHeaders.readOnly: "true"])
        let roTools = try #require(listRO["result"]?.objectValue?["tools"]?.arrayValue)
        #expect(roTools.count == 1)
        #expect(roTools[0].objectValue?["name"] == .string("demo_ping"))
        #expect(roTools[0].objectValue?["description"] == .string("Echo text safely."))
        #expect(roTools[0].objectValue?["_meta"]?.objectValue?[KitHeaders.readOnly] == .bool(true))

        // tools/call read
        let callOk = await client.callTool(name: "demo_ping", arguments: ["text": .string("hello")])
        #expect(callOk["result"]?.objectValue?["isError"] == .bool(false))
        #expect(callOk["result"]?.objectValue?["structuredContent"]?.objectValue?["echo"] == .string("hello"))

        // tools/call compaction
        let bigCall = await client.callTool(name: "demo_ping", arguments: ["text": .string(String(repeating: "x", count: 400))])
        let bigText = bigCall["result"]?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue ?? ""
        #expect(bigText.hasSuffix("...[truncated]"))

        // tools/call write blocked via header
        let blocked = await client.callTool(
            name: "demo_save",
            arguments: ["value": .string("v1")],
            headers: [KitHeaders.readOnly: "true", KitHeaders.requestID: "req-mcp-ro"]
        )
        #expect(blocked["result"]?.objectValue?["isError"] == .bool(true))
        let blockedText = blocked["result"]?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue ?? ""
        #expect(blockedText.contains("READ_ONLY_VIOLATION"))

        // tools/call write allowed
        let saved = await client.callTool(
            name: "demo_save",
            arguments: ["value": .string("v2")],
            headers: [KitHeaders.requestID: "req-mcp-ok"]
        )
        #expect(saved["result"]?.objectValue?["isError"] == .bool(false))
        #expect(await audit.events().count == 2)

        // Unknown tool, unknown method, invalid jsonrpc, notification
        let unknownTool = await client.callTool(name: "demo_missing")
        #expect(unknownTool["error"]?.objectValue?["code"] == .int(MCPServer<Void>.errInvalidParams))

        let unknownMethod = await client.request(method: "resources/unknown")
        #expect(unknownMethod["error"]?.objectValue?["code"] == .int(MCPServer<Void>.errMethodNotFound))

        let badVersion = await server.handleMessage(["jsonrpc": .string("1.0"), "id": .int(9), "method": .string("ping")], userContext: ())
        #expect(badVersion?["error"]?.objectValue?["code"] == .int(MCPServer<Void>.errInvalidRequest))

        let notification = await server.handleMessage(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")], userContext: ())
        #expect(notification == nil)
    }

    @Test("MCPServer serves over BufferMCPTransport and StdioMCPTransport pipes")
    func serverTransports() async throws {
        let server = try makeServer()
        let pingReq: JSONObject = ["jsonrpc": .string("2.0"), "id": .int(1), "method": .string("ping")]
        let notif: JSONObject = ["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")]

        let bufTransport = BufferMCPTransport(incoming: [(notif, .ndjson), (pingReq, .contentLength)])
        try await server.serve(transport: bufTransport, userContext: ())
        let frames = await bufTransport.writtenFrames()
        #expect(frames.count == 1)
        #expect(frames[0].1 == .contentLength)

        // Pipe-backed StdioMCPTransport test
        let inPipe = Pipe()
        let outPipe = Pipe()
        let encoded = try MCPFrameCodec.encodeFrame(pingReq, framing: .ndjson)
        try inPipe.fileHandleForWriting.write(contentsOf: encoded)
        try inPipe.fileHandleForWriting.close()

        let stdio = StdioMCPTransport(input: inPipe.fileHandleForReading, output: outPipe.fileHandleForWriting)
        try await server.serve(transport: stdio, userContext: ())
        try outPipe.fileHandleForWriting.close()

        let outData = try outPipe.fileHandleForReading.readToEnd() ?? Data()
        let decoded = try #require(try MCPFrameCodec.decodeNextFrame(from: outData))
        #expect(decoded.0["id"] == .int(1))
        #expect(decoded.0["error"] == nil)
    }

    @Test("VendorClient enforces origin allowlist, refuses redirects, forwards auth & request-id, and retries")
    func vendorClientGuardsAndRetries() async throws {
        actor Counter {
            var count = 0
            func next() -> Int {
                count += 1
                return count
            }
        }
        let counter = Counter()

        let transport = StubHTTPTransport { req in
            let n = await counter.next()
            if req.url?.path == "/redirect" {
                return (302, ["Location": "https://evil.example.com"], Data())
            }
            if req.url?.path == "/flaky" && n == 1 {
                return (429, ["Retry-After": "0"], Data("rate limited".utf8))
            }
            if req.url?.path == "/fail" {
                return (500, [:], Data("boom".utf8))
            }
            let payload = try JSONEncoder().encode(ApiPayload(ok: true, value: req.value(forHTTPHeaderField: "Authorization") ?? ""))
            return (200, ["X-Test": "yes"], payload)
        }

        let client = try VendorClient(
            config: VendorClientConfig(
                vendorLabel: "Acme",
                baseURL: URL(string: "https://api.acme.test")!,
                allowedOrigins: [URL(string: "https://alt.acme.test")!],
                auth: staticToken("secret-token"),
                defaultHeaders: ["Accept": "application/json"],
                retryPolicy: RetryPolicy(maxRetries: 2, baseBackoffSeconds: 0.0, maxBackoffSeconds: 0.1),
                transport: transport,
                sleep: { _ in }
            )
        )

        // Disallowed origin fails BEFORE touching transport
        await #expect(throws: KitError.self) {
            _ = try await client.doJSON(VendorRequest(pathOrURL: "https://evil.example.com/steal"), as: ApiPayload.self)
        }
        #expect(await transport.requests().isEmpty)

        // Retry on 429 then succeed
        let okRes = try await client.doJSON(
            VendorRequest(method: "GET", pathOrURL: "/flaky", query: ["a": "1"], requestID: "req-v1"),
            as: ApiPayload.self
        )
        #expect(okRes.statusCode == 200)
        #expect(okRes.data.ok)
        #expect(okRes.data.value == "Bearer secret-token")
        #expect(okRes.headers["x-test"] == "yes")

        let sent = await transport.requests()
        #expect(sent.count == 2)
        #expect(sent[0].value(forHTTPHeaderField: KitHeaders.requestID) == "req-v1")

        // Redirect refused
        await #expect(throws: KitError.self) {
            _ = try await client.doJSON(VendorRequest(pathOrURL: "/redirect"), as: ApiPayload.self)
        }

        // 500 upstream error
        await #expect(throws: KitError.self) {
            _ = try await client.doJSON(VendorRequest(pathOrURL: "/fail"), as: ApiPayload.self)
        }
    }
}
