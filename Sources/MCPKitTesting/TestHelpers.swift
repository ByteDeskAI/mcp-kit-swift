public import Foundation
#if canImport(FoundationNetworking)
public import FoundationNetworking
#endif
public import MCPKit

/// Deterministic in-memory MCP client for testing `MCPServer` without spawning subprocesses.
public actor InMemoryMCPClient<UserContext: Sendable> {
    private let server: MCPServer<UserContext>
    private let userContext: UserContext
    private var nextID: Int64 = 1

    public init(server: MCPServer<UserContext>, userContext: UserContext) {
        self.server = server
        self.userContext = userContext
    }

    public func request(
        method: String,
        params: JSONObject? = nil,
        headers: [String: String] = [:]
    ) async -> JSONObject {
        let id = nextID
        nextID += 1
        var payload: JSONObject = [
            "jsonrpc": .string(MCPServer<UserContext>.jsonRPCVersion),
            "id": .int(id),
            "method": .string(method),
        ]
        if let params {
            payload["params"] = .object(params)
        }
        return await server.handleMessage(payload, userContext: userContext, headers: headers) ?? [:]
    }

    public func initialize(headers: [String: String] = [:]) async -> JSONObject {
        await request(
            method: "initialize",
            params: [
                "protocolVersion": .string(server.config.protocolVersion),
                "clientInfo": .object([
                    "name": .string("mcp-kit-testing"),
                    "version": .string("1.0.0"),
                ]),
            ],
            headers: headers
        )
    }

    public func ping(headers: [String: String] = [:]) async -> JSONObject {
        await request(method: "ping", headers: headers)
    }

    public func listTools(headers: [String: String] = [:]) async -> JSONObject {
        await request(method: "tools/list", headers: headers)
    }

    public func callTool(
        name: String,
        arguments: JSONObject = [:],
        headers: [String: String] = [:]
    ) async -> JSONObject {
        await request(
            method: "tools/call",
            params: [
                "name": .string(name),
                "arguments": .object(arguments),
            ],
            headers: headers
        )
    }
}

/// Deterministic stubbed `HTTPTransport` for testing `VendorClient` with zero network traffic.
public actor StubHTTPTransport: HTTPTransport {
    public typealias Responder = @Sendable (URLRequest) async throws -> (Int, [String: String], Data)

    private var recordedRequests: [URLRequest] = []
    private let responder: Responder

    public init(responder: @escaping Responder) {
        self.responder = responder
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        recordedRequests.append(request)
        let (status, headers, body) = try await responder(request)
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
              )
        else {
            throw KitError(code: .internalError, message: "Failed to construct stub HTTPURLResponse")
        }
        return (body, response)
    }

    public func requests() -> [URLRequest] {
        recordedRequests
    }
}

/// In-memory `MCPTransport` backed by pre-loaded incoming frames and recorded outgoing frames.
public actor BufferMCPTransport: MCPTransport {
    private var incoming: [(JSONObject, MCPDetectedFraming)]
    private var outgoing: [(JSONObject, MCPDetectedFraming)] = []

    public init(incoming: [(JSONObject, MCPDetectedFraming)]) {
        self.incoming = incoming
    }

    public func readFrame() async throws -> (JSONObject, MCPDetectedFraming)? {
        guard !incoming.isEmpty else { return nil }
        return incoming.removeFirst()
    }

    public func writeFrame(_ payload: JSONObject, framing: MCPDetectedFraming) async throws {
        outgoing.append((payload, framing))
    }

    public func writtenFrames() -> [(JSONObject, MCPDetectedFraming)] {
        outgoing
    }
}
