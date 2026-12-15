public import Foundation

/// Structured audit record emitted for command executions (especially mutating writes).
public struct AuditEvent: Sendable, Codable, Equatable {
    public let timestamp: String
    public let requestID: String
    public let commandID: String
    public let mcpName: String
    public let surface: ExecutionSurface
    public let access: OperationAccess
    public let actor: String?
    public let ok: Bool
    public let errorCode: KitErrorCode?
    public let durationMs: Double

    public init(
        timestamp: String = ISO8601DateFormatter().string(from: Date()),
        requestID: String,
        commandID: String,
        mcpName: String,
        surface: ExecutionSurface,
        access: OperationAccess,
        actor: String? = nil,
        ok: Bool,
        errorCode: KitErrorCode? = nil,
        durationMs: Double
    ) {
        self.timestamp = timestamp
        self.requestID = requestID
        self.commandID = commandID
        self.mcpName = mcpName
        self.surface = surface
        self.access = access
        self.actor = actor
        self.ok = ok
        self.errorCode = errorCode
        self.durationMs = durationMs
    }
}

/// Sink port for structured audit events.
public protocol AuditWriter: Sendable {
    func record(_ event: AuditEvent) async throws
}

/// In-memory audit sink for tests and embedded inspection.
public actor MemoryAuditWriter: AuditWriter {
    private var storedEvents: [AuditEvent] = []

    public init() {}

    public func record(_ event: AuditEvent) async throws {
        storedEvents.append(event)
    }

    public func events() -> [AuditEvent] {
        storedEvents
    }

    public func clear() {
        storedEvents.removeAll()
    }
}

/// Append-only JSONL file audit sink.
public actor JSONLAuditWriter: AuditWriter {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func record(_ event: AuditEvent) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var line = try encoder.encode(event)
        line.append(0x0A) // newline

        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        if FileManager.default.fileExists(atPath: fileURL.path) {
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
        } else {
            try line.write(to: fileURL, options: .atomic)
        }
    }
}

/// No-op audit sink.
public struct NopAuditWriter: AuditWriter {
    public init() {}
    public func record(_ event: AuditEvent) async throws {}
}

/// Fan-out audit sink delivering each event to multiple writers.
public struct CompositeAuditWriter: AuditWriter {
    public let writers: [any AuditWriter]

    public init(_ writers: [any AuditWriter]) {
        self.writers = writers
    }

    public func record(_ event: AuditEvent) async throws {
        for writer in writers {
            try await writer.record(event)
        }
    }
}
