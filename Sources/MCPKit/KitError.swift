public import Foundation

/// Canonical error codes shared across mcp-kit-ts, mcp-kit-go, mcp-kit-py, and mcp-kit-swift.
public enum KitErrorCode: String, Sendable, Codable, Equatable, Hashable {
    case validationError = "VALIDATION_ERROR"
    case readOnlyViolation = "READ_ONLY_VIOLATION"
    case notFound = "NOT_FOUND"
    case conflict = "CONFLICT"
    case originViolation = "ORIGIN_VIOLATION"
    case rateLimited = "RATE_LIMITED"
    case upstreamError = "UPSTREAM_ERROR"
    case configError = "CONFIG_ERROR"
    case internalError = "INTERNAL_ERROR"
}

/// Wire-safe structured error payload.
public struct KitErrorPayload: Sendable, Codable, Equatable {
    public let code: KitErrorCode
    public let message: stringValueType
    public let details: JSONObject?

    public typealias stringValueType = String

    public init(code: KitErrorCode, message: String, details: JSONObject? = nil) {
        self.code = code
        self.message = message
        self.details = details
    }
}

/// Structured runtime error for MCP Kit Swift.
public struct KitError: Error, Sendable, Equatable, LocalizedError {
    public let code: KitErrorCode
    public let message: String
    public let details: JSONObject?

    public init(code: KitErrorCode, message: String, details: JSONObject? = nil) {
        self.code = code
        self.message = message
        self.details = details
    }

    public var errorDescription: String? {
        "[\(code.rawValue)] \(message)"
    }

    public func toPayload() -> KitErrorPayload {
        KitErrorPayload(code: code, message: message, details: details)
    }
}

/// Coerce any thrown error into a canonical `KitError`.
public func toKitError(_ error: any Error) -> KitError {
    if let kitError = error as? KitError {
        return kitError
    }
    return KitError(code: .internalError, message: String(describing: error))
}
