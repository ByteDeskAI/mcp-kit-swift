public import Foundation

/// Result of a single readiness probe check.
public struct ReadinessCheckResult: Sendable, Codable, Equatable {
    public let ok: Bool
    public let message: String?

    public init(ok: Bool, message: String? = nil) {
        self.ok = ok
        self.message = message
    }
}

/// Pluggable async readiness check closure.
public typealias ReadinessCheck = @Sendable () async -> ReadinessCheckResult

/// Canonical JSON health report served by `/healthz` and `/readyz`.
public struct HealthReport: Sendable, Codable, Equatable {
    public let ok: Bool
    public let status: String
    public let checks: [String: ReadinessCheckResult]

    public init(ok: Bool, status: String, checks: [String: ReadinessCheckResult] = [:]) {
        self.ok = ok
        self.status = status
        self.checks = checks
    }
}

/// Framework-agnostic HTTP response payload for `/healthz` and `/readyz` integration.
public struct HTTPResponsePayload: Sendable, Equatable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String], body: Data) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }
}

/// Standardized `/healthz` (liveness) and `/readyz` (readiness) probe registry.
public actor HealthRegistry {
    private var checks: [String: ReadinessCheck] = [:]

    public init(checks: [String: ReadinessCheck] = [:]) {
        self.checks = checks
    }

    public func register(name: String, check: @escaping ReadinessCheck) {
        checks[name] = check
    }

    public func unregister(name: String) {
        checks.removeValue(forKey: name)
    }

    /// Constant liveness probe (`/healthz`), always 200 OK.
    public func liveness() -> HTTPResponsePayload {
        let report = HealthReport(ok: true, status: "ok")
        return encodeReport(report, statusCode: 200)
    }

    /// Parallel readiness probe (`/readyz`), returning 200 when all checks pass and 503 otherwise.
    public func readiness(timeoutNanoseconds: UInt64 = 5_000_000_000) async -> HTTPResponsePayload {
        let snapshot = checks
        if snapshot.isEmpty {
            let report = HealthReport(ok: true, status: "ready", checks: [:])
            return encodeReport(report, statusCode: 200)
        }

        let results: [String: ReadinessCheckResult] = await withTaskGroup(
            of: (String, ReadinessCheckResult).self
        ) { group in
            for (name, check) in snapshot {
                group.addTask {
                    let result = await runWithTimeout(timeoutNanoseconds: timeoutNanoseconds, check: check)
                    return (name, result)
                }
            }
            var collected: [String: ReadinessCheckResult] = [:]
            for await (name, result) in group {
                collected[name] = result
            }
            return collected
        }

        let allOK = results.values.allSatisfy(\.ok)
        let report = HealthReport(
            ok: allOK,
            status: allOK ? "ready" : "not_ready",
            checks: results
        )
        return encodeReport(report, statusCode: allOK ? 200 : 503)
    }

    private func encodeReport(_ report: HealthReport, statusCode: Int) -> HTTPResponsePayload {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(report)) ?? Data("{\"ok\":false,\"status\":\"error\"}".utf8)
        return HTTPResponsePayload(
            statusCode: statusCode,
            headers: ["content-type": "application/json; charset=utf-8"],
            body: data
        )
    }
}

private func runWithTimeout(
    timeoutNanoseconds: UInt64,
    check: @escaping ReadinessCheck
) async -> ReadinessCheckResult {
    await withTaskGroup(of: ReadinessCheckResult?.self) { group in
        group.addTask {
            await check()
        }
        group.addTask {
            do {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                return ReadinessCheckResult(ok: false, message: "readiness check timed out")
            } catch {
                return nil
            }
        }
        for await outcome in group {
            if let outcome {
                group.cancelAll()
                return outcome
            }
        }
        return ReadinessCheckResult(ok: false, message: "readiness check cancelled")
    }
}
