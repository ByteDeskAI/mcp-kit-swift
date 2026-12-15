import Foundation
import Testing
@testable import MCPKit

@Suite("JSONValue, Errors, Guards, Audit, Compaction, and Health")
struct GuardsAuditErrorsTests {
    @Test("JSONValue round-trips all JSON types and typed accessors")
    func jsonValueRoundTrip() throws {
        let obj: JSONValue = .object([
            "null": .null,
            "bool": .bool(true),
            "int": .int(42),
            "double": .double(3.5),
            "str": .string("hello"),
            "arr": .array([.int(1), .string("two")]),
        ])
        let data = try obj.canonicalJSONData()
        let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        #expect(decoded == obj)

        let dict = try #require(decoded.objectValue)
        #expect(dict["bool"]?.boolValue == true)
        #expect(dict["int"]?.intValue == 42)
        #expect(dict["int"]?.doubleValue == 42.0)
        #expect(dict["double"]?.doubleValue == 3.5)
        #expect(dict["str"]?.stringValue == "hello")
        #expect(dict["arr"]?.arrayValue?.count == 2)
        #expect(dict["str"]?.intValue == nil)
        #expect(dict["null"]?.stringValue == nil)
        #expect(dict["null"]?.boolValue == nil)
        #expect(dict["null"]?.doubleValue == nil)
        #expect(dict["null"]?.arrayValue == nil)
        #expect(dict["null"]?.objectValue == nil)

        struct Sample: Codable, Equatable { let name: String; let count: Int }
        let sample = Sample(name: "swift", count: 6)
        let encoded = try JSONValue.from(sample)
        #expect(try JSONValue.from(encoded) == encoded)
        #expect(try encoded.decode(Sample.self) == sample)
        #expect(try encoded.decode(JSONValue.self) == encoded)
        #expect(try dict.canonicalJSONString().contains("\"str\":\"hello\""))
    }

    @Test("KitError payload and coercion")
    func kitErrorBehavior() {
        let err = KitError(
            code: .readOnlyViolation,
            message: "blocked",
            details: ["tool": .string("demo_delete")]
        )
        #expect(err.errorDescription == "[READ_ONLY_VIOLATION] blocked")
        let payload = err.toPayload()
        #expect(payload.code == .readOnlyViolation)
        #expect(payload.message == "blocked")
        #expect(payload.details?["tool"] == .string("demo_delete"))
        #expect(toKitError(err) == err)

        enum CustomErr: Error { case boom }
        let wrapped = toKitError(CustomErr.boom)
        #expect(wrapped.code == .internalError)
        #expect(wrapped.message.contains("boom"))
    }

    @Test("Read-only header, request ID, Kubernetes guard, and description formatting")
    func guardsBehavior() throws {
        #expect(isReadOnlyHeader(["X-MCP-Read-Only": "true"]) == true)
        #expect(isReadOnlyHeader(["x-mcp-read-only": "1"]) == true)
        #expect(isReadOnlyHeader(["x-mcp-read-only": "yes"]) == true)
        #expect(isReadOnlyHeader(["x-mcp-read-only": "on"]) == true)
        #expect(isReadOnlyHeader(["x-mcp-read-only": "false"]) == false)
        #expect(isReadOnlyHeader([:]) == false)

        #expect(extractRequestID(["X-Request-Id": " req-123 "]) == "req-123")
        #expect(extractRequestID(["x-request-id": "   "], generator: { "gen-1" }) == "gen-1")
        #expect(!extractRequestID([:]).isEmpty)

        try assertNotInKubernetes(environment: [:], fileExists: { _ in false })

        #expect(throws: KitError.self) {
            try assertNotInKubernetes(environment: ["KUBERNETES_SERVICE_HOST": "10.0.0.1"], fileExists: { _ in false })
        }
        #expect(throws: KitError.self) {
            try assertNotInKubernetes(environment: ["KUBERNETES_PORT": "tcp://10.0.0.1:443"], fileExists: { _ in false })
        }
        #expect(throws: KitError.self) {
            try assertNotInKubernetes(environment: [:], fileExists: { _ in true })
        }

        #expect(formatMCPToolDescription("Create item", readOnly: false) == "[WRITE] Create item")
        #expect(formatMCPToolDescription("[WRITE] Create item", readOnly: false) == "[WRITE] Create item")
        #expect(formatMCPToolDescription("[WRITE] Read item", readOnly: true) == "Read item")
        #expect(formatMCPToolDescription("Read item", readOnly: true) == "Read item")

        try validateToolInvariants(toolPrefix: "demo", mcpName: "demo_get", description: "Get item", readOnly: true)
        try validateToolInvariants(toolPrefix: "demo_", mcpName: "demo_put", description: "[WRITE] Put item", readOnly: false)

        #expect(throws: KitError.self) {
            try validateToolInvariants(toolPrefix: "demo", mcpName: "other_get", description: "Get", readOnly: true)
        }
        #expect(throws: KitError.self) {
            try validateToolInvariants(toolPrefix: "demo", mcpName: "demo_get", description: "   ", readOnly: true)
        }
        #expect(throws: KitError.self) {
            try validateToolInvariants(toolPrefix: "demo", mcpName: "demo_put", description: "Missing prefix", readOnly: false)
        }
        #expect(throws: KitError.self) {
            try validateToolInvariants(toolPrefix: "demo", mcpName: "demo_get", description: "[WRITE] Bad read", readOnly: true)
        }
    }

    @Test("Audit writers: Memory, JSONL, Nop, Composite")
    func auditWriters() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let logFile = tempDir.appendingPathComponent("audit.jsonl")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let memory = MemoryAuditWriter()
        let jsonl = JSONLAuditWriter(fileURL: logFile)
        let nop = NopAuditWriter()
        let composite = CompositeAuditWriter([memory, jsonl, nop])

        let ev1 = AuditEvent(
            requestID: "req-1",
            commandID: "item.create",
            mcpName: "demo_create",
            surface: .mcp,
            access: .write,
            actor: "ryan",
            ok: true,
            durationMs: 1.5
        )
        let ev2 = AuditEvent(
            requestID: "req-2",
            commandID: "item.delete",
            mcpName: "demo_delete",
            surface: .cli,
            access: .destructive,
            ok: false,
            errorCode: .readOnlyViolation,
            durationMs: 0.2
        )

        try await composite.record(ev1)
        try await composite.record(ev2)

        let recorded = await memory.events()
        #expect(recorded.count == 2)
        #expect(recorded[0] == ev1)
        #expect(recorded[1] == ev2)

        let lines = try String(contentsOf: logFile, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
        #expect(lines.count == 2)

        await memory.clear()
        #expect(await memory.events().isEmpty)
    }

    @Test("Compaction clamps text and lists to byte budget")
    func compactionBehavior() throws {
        let short = compactText("hello", budget: CompactionBudget(maxBytes: 256))
        #expect(!short.truncated)
        #expect(short.text == "hello")

        let longText = String(repeating: "a", count: 400)
        let clamped = compactText(longText, budget: CompactionBudget(maxBytes: 256))
        #expect(clamped.truncated)
        #expect(clamped.originalBytes == 400)
        #expect(clamped.text.utf8.count <= 256)
        #expect(clamped.text.hasSuffix("...[truncated]"))

        let items = (0..<50).map { "item-\($0)-padding-text" }
        let compacted = try compactList(items, budget: CompactionBudget(maxBytes: 256))
        #expect(compacted.truncated)
        #expect(compacted.total == 50)
        #expect(compacted.items.count + compacted.omitted == 50)
        #expect(try jsonByteCount(compacted.items) <= 256)
    }

    @Test("HealthRegistry liveness, readiness, failure, and timeout")
    func healthRegistryBehavior() async throws {
        let registry = HealthRegistry()

        let live = await registry.liveness()
        #expect(live.statusCode == 200)
        let liveReport = try JSONDecoder().decode(HealthReport.self, from: live.body)
        #expect(liveReport.ok && liveReport.status == "ok")

        let emptyReady = await registry.readiness()
        #expect(emptyReady.statusCode == 200)

        await registry.register(name: "db") { ReadinessCheckResult(ok: true, message: "connected") }
        let okReady = await registry.readiness()
        #expect(okReady.statusCode == 200)

        await registry.register(name: "cache") { ReadinessCheckResult(ok: false, message: "down") }
        let failReady = await registry.readiness()
        #expect(failReady.statusCode == 503)
        let failReport = try JSONDecoder().decode(HealthReport.self, from: failReady.body)
        #expect(!failReport.ok && failReport.status == "not_ready")

        await registry.unregister(name: "cache")
        await registry.register(name: "slow") {
            try? await Task.sleep(nanoseconds: 500_000_000)
            return ReadinessCheckResult(ok: true)
        }
        let timedOut = await registry.readiness(timeoutNanoseconds: 20_000_000)
        #expect(timedOut.statusCode == 503)
    }
}
