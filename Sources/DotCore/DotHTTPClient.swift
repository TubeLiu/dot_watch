import Foundation
import CryptoKit

final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Experimental endpoints are isolated here. No persisted cookies, cache, or redirects.
public final class DotHTTPClient: Sendable {
    private let session: URLSession
    private let credentials: ChatGPTCredentials

    public init(credentials: ChatGPTCredentials) {
        self.credentials = credentials
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }

    init(credentials: ChatGPTCredentials, session: URLSession) {
        self.credentials = credentials
        self.session = session
    }

    deinit { session.invalidateAndCancel() }

    public func discover() async throws -> DotIdentity {
        try DotIdentity(primary: await authenticatedJSON(EndpointPolicy.api.appendingPathComponent("tbo/primary")))
    }

    public func verifyThread(_ dot: DotIdentity) async throws {
        let url = EndpointPolicy.cloud.appendingPathComponent("v1/threads").appendingPathComponent(dot.threadID)
        let response = try await authenticatedJSON(url)
        guard response["thread"]["id"].string == dot.threadID else { throw DotError.identityMismatch }
    }

    public func snapshot(_ snapshot: DotIdentity.Snapshot) async throws -> Data {
        try EndpointPolicy.validateSnapshot(snapshot.url)
        // Signed asset URLs are sufficient. Never send account authorization to the CDN.
        var request = URLRequest(url: snapshot.url)
        request.httpMethod = "GET"
        let (data, response) = try await session.data(for: request)
        try Self.check(response)
        guard data.count <= 16 * 1024 * 1024 else { throw DotError.invalidResponse }
        guard Self.sha256(data) == snapshot.sha256 else { throw DotError.snapshotMismatch }
        return data
    }

    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func authenticatedJSON(_ url: URL) async throws -> JSONValue {
        let (data, response) = try await authenticatedRequest(url)
        try Self.check(response)
        return try JSONValue.decode(data)
    }

    func authenticatedRequest(_ url: URL, method: String = "GET", body: JSONValue? = nil,
                              deadline: Duration? = nil) async throws -> (Data, HTTPURLResponse) {
        try EndpointPolicy.validateAuthenticated(url)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer " + credentials.accessToken, forHTTPHeaderField: "Authorization")
        request.setValue(credentials.accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        request.setValue("codex", forHTTPHeaderField: "X-OpenAI-Product-Sku")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("DotWatchDiagnostic/0.1", forHTTPHeaderField: "User-Agent")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try body.encoded()
        }
        let label = DotHTTPDiagnostics.label(url), host = url.host ?? ""
        let metrics = DotHTTPMetricsCollector()
        let started = ContinuousClock.now
        let data: Data, received: URLResponse
        do { (data, received) = try await perform(request, metrics: metrics, deadline: deadline) }
        catch {
            var entry: [String: Any] = ["request": label, "host": host,
                                        "error": (error as? URLError).map { "network_\($0.code.rawValue)" } ?? "other"]
            entry["elapsed_ms"] = Self.milliseconds(since: started)
            entry.merge(metrics.summary) { current, _ in current }
            DotHTTPDiagnostics.shared.record(entry)
            throw error
        }
        guard let response = received as? HTTPURLResponse else { throw DotError.invalidResponse }
        var entry: [String: Any] = ["request": label, "host": host, "status": response.statusCode, "bytes": data.count,
            "content_type": response.value(forHTTPHeaderField: "Content-Type") ?? "",
            "server": response.value(forHTTPHeaderField: "Server") ?? "",
            "via": response.value(forHTTPHeaderField: "Via") ?? "",
            "cloudflare_ray": response.value(forHTTPHeaderField: "CF-Ray") != nil]
        if response.statusCode >= 400 { entry["error_body"] = DotHTTPDiagnostics.errorBodyPrefix(data) }
        entry["elapsed_ms"] = Self.milliseconds(since: started)
        entry.merge(metrics.summary) { current, _ in current }
        DotHTTPDiagnostics.shared.record(entry)
        guard data.count <= 8 * 1024 * 1024 else { throw DotError.invalidResponse }
        return (data, response)
    }

    /// A total wall-clock budget for retryable, idempotent stop requests only.
    /// Cancelling URLSession's async task cancels the request. The caller retains
    /// the call ID and may retry if a response was lost. Never use this shortened
    /// budget to silently retry an allocation whose result is unknown.
    private func perform(_ request: URLRequest, metrics: DotHTTPMetricsCollector,
                         deadline: Duration?) async throws -> (Data, URLResponse) {
        guard let deadline else { return try await session.data(for: request, delegate: metrics) }
        return try await withThrowingTaskGroup(of: HTTPResult.self) { group in
            group.addTask { [session] in
                let (data, response) = try await session.data(for: request, delegate: metrics)
                return HTTPResult(data: data, response: response)
            }
            group.addTask {
                try await Task.sleep(for: deadline)
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw URLError(.cancelled) }
            return (result.data, result.response)
        }
    }

    // A completed URLResponse is immutable; it is consumed only after the
    // URLSession task returns, and not modified by either child task.
    private struct HTTPResult: @unchecked Sendable {
        let data: Data
        let response: URLResponse
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let value = start.duration(to: .now).components
        return Int(value.seconds * 1_000 + value.attoseconds / 1_000_000_000_000_000)
    }

    private static func check(_ response: URLResponse) throws {
        guard let response = response as? HTTPURLResponse else { throw DotError.invalidResponse }
        guard response.statusCode == 200 else { throw DotError.http(response.statusCode) }
    }
}
