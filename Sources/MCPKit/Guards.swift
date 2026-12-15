public import Foundation

/// Canonical HTTP/MCP header names enforced across all MCP Kit runtimes.
public enum KitHeaders {
    public static let readOnly = "x-mcp-read-only"
    public static let requestID = "x-request-id"
}

private let truthyHeaderValues: Set<String> = ["1", "true", "yes", "on"]
private let kubernetesServiceAccountTokenPath = "/var/run/secrets/kubernetes.io/serviceaccount/token"

private func headerValueCaseInsensitive(_ headers: [String: String], name: String) -> String? {
    let target = name.lowercased()
    for (key, value) in headers {
        if key.lowercased() == target {
            return value
        }
    }
    return nil
}

/// Return `true` when the canonical `x-mcp-read-only` header requests read-only mode.
public func isReadOnlyHeader(_ headers: [String: String]) -> Bool {
    guard let raw = headerValueCaseInsensitive(headers, name: KitHeaders.readOnly) else {
        return false
    }
    return truthyHeaderValues.contains(raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
}

/// Extract `x-request-id` from headers or generate a fallback identifier.
public func extractRequestID(
    _ headers: [String: String],
    generator: (@Sendable () -> String)? = nil
) -> String {
    if let raw = headerValueCaseInsensitive(headers, name: KitHeaders.requestID) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
    }
    if let generator {
        return generator()
    }
    return UUID().uuidString.lowercased()
}

/// Refuse to start a local file-backed MCP server inside a Kubernetes pod.
public func assertNotInKubernetes(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
) throws {
    if let host = environment["KUBERNETES_SERVICE_HOST"], !host.isEmpty {
        throw KitError(
            code: .configError,
            message: "Refusing local file-based mode inside Kubernetes: KUBERNETES_SERVICE_HOST is set"
        )
    }
    if let port = environment["KUBERNETES_PORT"], !port.isEmpty {
        throw KitError(
            code: .configError,
            message: "Refusing local file-based mode inside Kubernetes: KUBERNETES_PORT is set"
        )
    }
    if fileExists(kubernetesServiceAccountTokenPath) {
        throw KitError(
            code: .configError,
            message: "Refusing local file-based mode inside Kubernetes: service account token present at \(kubernetesServiceAccountTokenPath)"
        )
    }
}

/// Normalize an MCP tool description so mutating tools always carry `[WRITE] ` and read-only tools never do.
public func formatMCPToolDescription(_ description: String, readOnly: Bool) -> String {
    let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
    let stripped: String
    if trimmed.lowercased().hasPrefix("[write]") {
        let index = trimmed.index(trimmed.startIndex, offsetBy: 7)
        stripped = trimmed[index...].trimmingCharacters(in: .whitespacesAndNewlines)
    } else {
        stripped = trimmed
    }
    return readOnly ? stripped : "[WRITE] \(stripped)"
}

/// Validate MCP tool naming and `[WRITE]` prefix invariants at startup.
public func validateToolInvariants(
    toolPrefix: String,
    mcpName: String,
    description: String,
    readOnly: Bool
) throws {
    let normalizedPrefix = toolPrefix.hasSuffix("_") ? toolPrefix : "\(toolPrefix)_"
    if !toolPrefix.isEmpty && !mcpName.hasPrefix(normalizedPrefix) {
        throw KitError(
            code: .configError,
            message: "MCP tool '\(mcpName)' must start with tool prefix '\(normalizedPrefix)'"
        )
    }
    let trimmedDesc = description.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmedDesc.isEmpty {
        throw KitError(
            code: .configError,
            message: "MCP tool '\(mcpName)' must have a non-empty description"
        )
    }
    let hasWritePrefix = trimmedDesc.hasPrefix("[WRITE] ") || trimmedDesc == "[WRITE]"
    if !readOnly && !hasWritePrefix {
        throw KitError(
            code: .configError,
            message: "Mutating MCP tool '\(mcpName)' description must start with '[WRITE] '"
        )
    }
    if readOnly && hasWritePrefix {
        throw KitError(
            code: .configError,
            message: "Read-only MCP tool '\(mcpName)' description must not start with '[WRITE]'"
        )
    }
}
