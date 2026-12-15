public import Foundation
#if canImport(FoundationNetworking)
public import FoundationNetworking
#endif

/// Async token provider for upstream vendor calls.
public typealias TokenSource = @Sendable () async throws -> String

/// Static bearer token source helper.
public func staticToken(_ token: String) -> TokenSource {
    return {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw KitError(code: .configError, message: "Vendor auth token must be non-empty")
        }
        return trimmed
    }
}

/// Pluggable HTTP transport port for `VendorClient` (enables zero-network unit testing).
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

private final class RedirectRefusingDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Default `URLSession`-backed HTTP transport that never follows HTTP redirects.
public final class URLSessionHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let session: URLSession

    public init(configuration: URLSessionConfiguration = .ephemeral) {
        self.session = URLSession(
            configuration: configuration,
            delegate: RedirectRefusingDelegate(),
            delegateQueue: nil
        )
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw KitError(code: .upstreamError, message: "Non-HTTP response received")
        }
        return (data, http)
    }
}

/// Retry and backoff policy for transient vendor failures.
public struct RetryPolicy: Sendable, Equatable {
    public let maxRetries: Int
    public let baseBackoffSeconds: Double
    public let maxBackoffSeconds: Double
    public let retryRateLimited: Bool

    public init(
        maxRetries: Int = 2,
        baseBackoffSeconds: Double = 0.2,
        maxBackoffSeconds: Double = 5.0,
        retryRateLimited: Bool = true
    ) {
        self.maxRetries = max(0, maxRetries)
        self.baseBackoffSeconds = max(0, baseBackoffSeconds)
        self.maxBackoffSeconds = max(baseBackoffSeconds, maxBackoffSeconds)
        self.retryRateLimited = retryRateLimited
    }
}

/// Configuration for `VendorClient`.
public struct VendorClientConfig: Sendable {
    public let vendorLabel: String
    public let baseURL: URL
    public let allowedOrigins: [URL]
    public let auth: TokenSource?
    public let defaultHeaders: [String: String]
    public let timeoutSeconds: TimeInterval
    public let retryPolicy: RetryPolicy
    public let transport: any HTTPTransport
    public let sleep: @Sendable (UInt64) async throws -> Void

    public init(
        vendorLabel: String? = nil,
        baseURL: URL,
        allowedOrigins: [URL] = [],
        auth: TokenSource? = nil,
        defaultHeaders: [String: String] = [:],
        timeoutSeconds: TimeInterval = 30.0,
        retryPolicy: RetryPolicy = RetryPolicy(),
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        sleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) {
        self.vendorLabel = vendorLabel ?? baseURL.host ?? "vendor"
        self.baseURL = baseURL
        self.allowedOrigins = allowedOrigins
        self.auth = auth
        self.defaultHeaders = defaultHeaders
        self.timeoutSeconds = timeoutSeconds
        self.retryPolicy = retryPolicy
        self.transport = transport
        self.sleep = sleep
    }
}

/// Outbound vendor HTTP request descriptor.
public struct VendorRequest: Sendable {
    public let method: String
    public let pathOrURL: String
    public let query: [String: String]
    public let headers: [String: String]
    public let body: Data?
    public let requestID: String?

    public init(
        method: String = "GET",
        pathOrURL: String,
        query: [String: String] = [:],
        headers: [String: String] = [:],
        body: Data? = nil,
        requestID: String? = nil
    ) {
        self.method = method.uppercased()
        self.pathOrURL = pathOrURL
        self.query = query
        self.headers = headers
        self.body = body
        self.requestID = requestID
    }
}

/// Decoded 2xx response from a vendor API.
public struct VendorResponse<T: Decodable & Sendable>: Sendable {
    public let data: T
    public let statusCode: Int
    public let headers: [String: String]

    public init(data: T, statusCode: Int, headers: [String: String]) {
        self.data = data
        self.statusCode = statusCode
        self.headers = headers
    }
}

/// Origin-guarded, redirect-refusing HTTP client with bearer auth, `x-request-id` propagation, and retry/backoff.
public final class VendorClient: Sendable {
    private let config: VendorClientConfig
    private let allowedOriginSet: Set<String>

    public init(config: VendorClientConfig) throws {
        guard let baseOrigin = Self.originString(for: config.baseURL) else {
            throw KitError(code: .configError, message: "Invalid baseURL: \(config.baseURL.absoluteString)")
        }
        var origins: Set<String> = [baseOrigin]
        for url in config.allowedOrigins {
            guard let origin = Self.originString(for: url) else {
                throw KitError(code: .configError, message: "Invalid allowedOrigin: \(url.absoluteString)")
            }
            origins.insert(origin)
        }
        self.config = config
        self.allowedOriginSet = origins
    }

    /// Execute an HTTP request and decode the JSON response body into `T`.
    public func doJSON<T: Decodable & Sendable>(
        _ request: VendorRequest,
        as type: T.Type = T.self
    ) async throws -> VendorResponse<T> {
        let targetURL = try resolveAndGuardURL(pathOrURL: request.pathOrURL, query: request.query)

        // Origin guard runs BEFORE reading auth token so secrets are never fetched for untrusted origins.
        var urlRequest = URLRequest(url: targetURL, timeoutInterval: config.timeoutSeconds)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body

        for (k, v) in config.defaultHeaders {
            urlRequest.setValue(v, forHTTPHeaderField: k)
        }
        if request.body != nil && urlRequest.value(forHTTPHeaderField: "Content-Type") == nil {
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for (k, v) in request.headers {
            urlRequest.setValue(v, forHTTPHeaderField: k)
        }
        if let reqID = request.requestID, !reqID.isEmpty {
            urlRequest.setValue(reqID, forHTTPHeaderField: KitHeaders.requestID)
        }
        if let auth = config.auth {
            let token = try await auth()
            urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        var attempt = 0
        while true {
            let (data, http) = try await config.transport.send(urlRequest)
            let status = http.statusCode

            // Refuse HTTP redirects to prevent bearer token leakage.
            if (300..<400).contains(status) {
                throw KitError(
                    code: .originViolation,
                    message: "\(config.vendorLabel) refused HTTP \(status) redirect for \(targetURL.absoluteString)"
                )
            }

            if (200..<300).contains(status) {
                let decoded: T
                do {
                    decoded = try JSONDecoder().decode(T.self, from: data)
                } catch {
                    throw KitError(
                        code: .upstreamError,
                        message: "Failed to decode \(config.vendorLabel) response: \(error.localizedDescription)"
                    )
                }
                var headersMap: [String: String] = [:]
                for (k, v) in http.allHeaderFields {
                    if let keyStr = k as? String, let valStr = v as? String {
                        headersMap[keyStr.lowercased()] = valStr
                    }
                }
                return VendorResponse(data: decoded, statusCode: status, headers: headersMap)
            }

            let isRetryable = shouldRetry(method: request.method, status: status)
            if isRetryable && attempt < config.retryPolicy.maxRetries {
                let delaySeconds = computeBackoffSeconds(attempt: attempt, response: http)
                attempt += 1
                if delaySeconds > 0 {
                    try await config.sleep(UInt64(delaySeconds * 1_000_000_000))
                }
                continue
            }

            let bodyText = String(data: data, encoding: .utf8) ?? ""
            let code: KitErrorCode = (status == 429) ? .rateLimited : .upstreamError
            throw KitError(
                code: code,
                message: "\(config.vendorLabel) \(request.method) \(targetURL.absoluteString) failed with HTTP \(status)\(bodyText.isEmpty ? "" : ": \(bodyText)")",
                details: ["status": .int(Int64(status))]
            )
        }
    }

    private func resolveAndGuardURL(pathOrURL: String, query: [String: String]) throws -> URL {
        let resolved: URL
        if pathOrURL.lowercased().hasPrefix("http://") || pathOrURL.lowercased().hasPrefix("https://") {
            guard let full = URL(string: pathOrURL) else {
                throw KitError(code: .validationError, message: "Invalid URL '\(pathOrURL)'")
            }
            resolved = full
        } else {
            guard let relative = URL(string: pathOrURL, relativeTo: config.baseURL)?.absoluteURL else {
                throw KitError(code: .validationError, message: "Invalid relative path '\(pathOrURL)'")
            }
            resolved = relative
        }

        guard let origin = Self.originString(for: resolved), allowedOriginSet.contains(origin) else {
            throw KitError(
                code: .originViolation,
                message: "Origin not allowed for \(config.vendorLabel): \(resolved.absoluteString)"
            )
        }

        if query.isEmpty {
            return resolved
        }

        guard var components = URLComponents(url: resolved, resolvingAgainstBaseURL: false) else {
            return resolved
        }
        var items = components.queryItems ?? []
        for key in query.keys.sorted() {
            items.append(URLQueryItem(name: key, value: query[key]))
        }
        components.queryItems = items
        return components.url ?? resolved
    }

    private func shouldRetry(method: String, status: Int) -> Bool {
        if status == 429 {
            return config.retryPolicy.retryRateLimited
        }
        let idempotentMethods: Set<String> = ["GET", "HEAD", "OPTIONS", "PUT", "DELETE"]
        return idempotentMethods.contains(method) && (status == 502 || status == 503 || status == 504)
    }

    private func computeBackoffSeconds(attempt: Int, response: HTTPURLResponse) -> Double {
        if let retryAfter = response.value(forHTTPHeaderField: "Retry-After"),
           let seconds = Double(retryAfter.trimmingCharacters(in: .whitespaces)),
           seconds >= 0
        {
            return min(seconds, config.retryPolicy.maxBackoffSeconds)
        }
        let exp = config.retryPolicy.baseBackoffSeconds * pow(2.0, Double(attempt))
        return min(exp, config.retryPolicy.maxBackoffSeconds)
    }

    private static func originString(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty
        else {
            return nil
        }
        let defaultPort = (scheme == "https") ? 443 : 80
        let port = url.port ?? defaultPort
        return "\(scheme)://\(host):\(port)"
    }
}
