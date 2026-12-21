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
    private let recordDiagnostics: Bool
    // Each preflight has its own client. Keep only numeric GET timings and
    // let the dial which actually consumes that result copy them into its log.
    private let lookupMetrics = DotHTTPDiagnostics()
    public var verificationTimings: [String: Int] {
        var values = [String: Int]()
        for item in lookupMetrics.snapshot {
            let prefix = item["request"] as? String == "dot_lookup" ? "primary_" : "thread_"
            for name in ["elapsed_ms", "before_send_ms", "connect_ms", "tls_ms", "wait_first_byte_ms", "response_to_task_end_ms"] {
                if let duration = item[name] as? Int { values[prefix + name] = duration }
            }
            if let reused = item["reused_connection"] as? Bool { values[prefix + "reused"] = reused ? 1 : 0 }
        }
        return values
    }

    #if os(watchOS)
    // Keep only the transport warm between calls. Each request still supplies
    // its own checked credentials, with no cookies, cache or credential store.
    private static let watchSession = makeSession()
    #endif

    public init(credentials: ChatGPTCredentials, recordDiagnostics: Bool = true) {
        self.recordDiagnostics = recordDiagnostics
        self.credentials = credentials
        #if os(watchOS)
        session = Self.watchSession
        #else
        session = Self.makeSession()
        #endif
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        #if os(watchOS)
        configuration.urlCredentialStorage = nil
        #endif
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }

    init(credentials: ChatGPTCredentials, session: URLSession) {
        self.credentials = credentials
        self.session = session
        recordDiagnostics = true
    }

    deinit {
        #if os(watchOS)
        if session === Self.watchSession { return }
        #endif
        session.invalidateAndCancel()
    }

    /// Use a separate, ephemeral pool for a single retry of a stalled read.
    /// Never used to repeat a call allocation or a context POST.
    public func freshReadClient() -> DotHTTPClient {
        DotHTTPClient(credentials: credentials, session: isolatedSession())
    }

    public func discoverForPhoneSetup() async throws -> DotIdentity {
        do { return try await DotVoiceVerification.boundedRead { try await self.discover() } }
        catch where DotVoiceVerification.retryableRead(error) {
            try Task.checkCancellation()
            let retry = freshReadClient()
            return try await DotVoiceVerification.boundedRead { try await retry.discover() }
        }
    }

    public func discover() async throws -> DotIdentity {
        try DotIdentity(primary: await authenticatedJSON(EndpointPolicy.api.appendingPathComponent("tbo/primary")))
    }

    public func verifyThread(_ dot: DotIdentity) async throws {
        try await verifyThread(DotVoiceVerification.Target(dot))
    }

    public func verifyThread(_ target: DotVoiceVerification.Target) async throws {
        let url = EndpointPolicy.cloud.appendingPathComponent("v1/threads").appendingPathComponent(target.threadID)
        let response = try await authenticatedJSON(url)
        guard response["thread"]["id"].string == target.threadID else { throw DotError.identityMismatch }
    }

    /// Optional Dot preparation. Never fetch room contents or retain response
    /// tokens. A 202 acknowledges scheduling only. Never retry this POST.
    public struct ContextResult: Sendable {
        public let outcome: String
        public let status: Int?
        public let source: String
    }

    public func prepareContext(for verified: DotVoiceVerification) async -> ContextResult {
        let dot = verified.dot
        var source = "profile"
        func result(_ outcome: String, _ status: Int? = nil) -> ContextResult {
            ContextResult(outcome: outcome, status: status, source: source)
        }
        do {
            try Task.checkCancellation()
            guard ContinuousClock.now < verified.preparationDeadline else { return result("expired") }
            var room = dot.contextRoom
            if room == .missing {
                source = "by_thread"
                let url = EndpointPolicy.api.appendingPathComponent("tbo/by-thread").appendingPathComponent(dot.threadID)
                let (data, response) = try await authenticatedRequest(url, deadline: .seconds(2))
                guard response.statusCode == 200 else { return result("lookup_failed", response.statusCode) }
                let profile = try JSONValue.decode(data)
                guard profile["id"].string == dot.dotID, profile["active_root_thread_id"].string == dot.threadID
                else { return result("mismatch") }
                room = DotIdentity.personalRoom(profile)
            }
            guard case let .known(id) = room else { return result(room == .missing ? "missing" : "ineligible") }
            let url = EndpointPolicy.api.appendingPathComponent("messaging/rooms").appendingPathComponent(id)
                .appendingPathComponent("aeon/prepare")
            try Task.checkCancellation()
            guard ContinuousClock.now < verified.preparationDeadline else { return result("expired") }
            let (_, response) = try await authenticatedRequest(url, method: "POST", deadline: .seconds(4))
            let code = response.statusCode
            return result((200...299).contains(code) ? "accepted" : "rejected", code)
        } catch {
            if Task.isCancelled { return result("cancelled") }
            return result((error as? URLError)?.code == .timedOut ? "timeout" : "failed")
        }
    }

    /// Use the same authenticated, read-only primary route that already
    /// supplied a reusable connection for ticket creation. Never send test
    /// requests to a call URL. Do not cache or use the returned identity.
    public func warmAuthenticatedStopPool() async -> String {
        do {
            try Task.checkCancellation()
            let url = EndpointPolicy.api.appendingPathComponent("tbo/primary")
            let (_, response) = try await authenticatedRequest(url, deadline: .seconds(3), warmingStop: true)
            return response.statusCode == 200 ? "responded" : "rejected"
        } catch {
            if Task.isCancelled { return "cancelled" }
            return (error as? URLError)?.code == .timedOut ? "timeout" : "failed"
        }
    }

    /// One read-only request on the exact session and origin used by STOP.
    /// No call identifiers, auth, cookies or response body. Never gate release
    /// on this task or interpret its status as a successful call operation.
    public func warmStopConnection() async -> String {
        await warmStopConnection(requireSuccess: false)
    }

    /// Keep the original first delay. Shorten only the gaps after a
    /// successful response, with a fixed budget for short calls.
    /// Never probe a call URL, attach credentials, retry a rejection, or
    /// wait for this task before sending STOP. The owner cancels it on End.
    public func maintainStopPool() async -> String {
        await maintainStopPool(delays: Self.stopPoolDelays)
    }

    static let stopPoolDelays: [Duration] = [.milliseconds(2200)] + Array(repeating: .milliseconds(650), count: 4)

    func maintainStopPool(delays: [Duration]) async -> String {
        let deadline = ContinuousClock.now + .seconds(10)
        for (index, delay) in delays.prefix(Self.stopPoolDelays.count).enumerated() {
            do { try await Task.sleep(for: delay) } catch { return "cancelled" }
            guard ContinuousClock.now < deadline else { return "window_elapsed" }
            let result = await warmStopConnection(requireSuccess: true, sequence: index + 1)
            guard result == "responded" else { return result }
        }
        return "completed"
    }

    private func warmStopConnection(requireSuccess: Bool, sequence: Int? = nil) async -> String {
        guard !Task.isCancelled else { return "cancelled" }
        let started = ContinuousClock.now
        let metrics = DotHTTPMetricsCollector(interactive: true)
        let origin = EndpointPolicy.api.deletingLastPathComponent()
        var request = URLRequest(url: origin, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "HEAD"
        request.httpShouldHandleCookies = false
        #if os(watchOS)
        request.networkServiceType = .responsiveData
        #endif
        var entry: [String: Any] = ["request": "stop_pool_warmup"]
        entry["warmup_number"] = sequence
        defer {
            entry["elapsed_ms"] = Self.milliseconds(since: started)
            entry.merge(metrics.summary) { current, _ in current }
            if recordDiagnostics { DotHTTPDiagnostics.shared.record(entry, started: started) }
        }
        do {
            let (_, response) = try await perform(request, on: session, metrics: metrics, deadline: .seconds(3))
            guard let response = response as? HTTPURLResponse else { return "invalid" }
            entry["status"] = response.statusCode
            if requireSuccess && !(200...299).contains(response.statusCode) { return "rejected" }
            return "responded"
        } catch {
            let status = Task.isCancelled ? "cancelled" : (error is BudgetExpired ? "timeout" : "failed")
            entry["error"] = status
            return status
        }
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
                              deadline: Duration? = nil, automaticRetry: Bool = false,
                              isolatedStop: Bool = false, warmingStop: Bool = false) async throws -> (Data, HTTPURLResponse) {
        try EndpointPolicy.validateAuthenticated(url)
        try EndpointPolicy.validateVoiceRequest(url, method: method)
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
        if warmingStop {
            guard url == EndpointPolicy.api.appendingPathComponent("tbo/primary"), method == "GET", body == nil,
                  !isolatedStop, !automaticRetry else { throw DotError.unsafeURL }
        }
        let label = warmingStop ? "stop_pool_primary" : DotHTTPDiagnostics.label(url)
        #if os(watchOS)
        if label != "other" { request.networkServiceType = .responsiveData }
        let metrics = DotHTTPMetricsCollector(interactive: label == "call_stop" || label == "edge_refresh")
        #else
        let metrics = DotHTTPMetricsCollector()
        #endif
        let started = ContinuousClock.now
        var entry: [String: Any] = ["request": label]
        let isolated = isolatedStop && label == "call_stop"
        if label == "call_stop" {
            entry["automatic_retry"] = automaticRetry
            entry["session_kind"] = isolated ? "isolated" : "standard"
            if let deadline {
                let value = deadline.components
                entry["budget_ms"] = Int(value.seconds * 1000 + value.attoseconds / 1_000_000_000_000_000)
            }
        }
        defer {
            entry["elapsed_ms"] = Self.milliseconds(since: started)
            entry.merge(metrics.summary) { current, _ in current }
            if let phase = DotHTTPDiagnostics.slowStopPhase(entry) { entry["slow_stop_phase"] = phase }
            if label == "dot_lookup" || label == "thread_check" { lookupMetrics.record(entry, started: started) }
            if recordDiagnostics { DotHTTPDiagnostics.shared.record(entry, started: started) }
        }
        // Copy configuration (including injected test protocols), never cookies,
        // credentials, storage or redirects. The OS still decides socket reuse.
        let transport = isolated ? isolatedSession() : session
        defer { if isolated { transport.finishTasksAndInvalidate() } }
        let data: Data, received: URLResponse
        do { (data, received) = try await perform(request, on: transport, metrics: metrics, deadline: deadline) }
        catch is BudgetExpired {
            entry["timeout_source"] = "app_deadline"
            entry["error"] = "network_\(URLError.timedOut.rawValue)"
            throw URLError(.timedOut)
        } catch {
            if (error as? URLError)?.code == .timedOut { entry["timeout_source"] = "url_session" }
            entry["error"] = (error as? URLError).map { "network_\($0.code.rawValue)" } ?? "other"
            throw error
        }
        guard let response = received as? HTTPURLResponse else { throw DotError.invalidResponse }
        entry["status"] = response.statusCode
        if recordDiagnostics {
            let intervals = DotHTTPDiagnostics.serverDurations(response)
            if !intervals.isEmpty { entry["server_timing"] = intervals }
        }
        entry["bytes"] = data.count
        entry["cloudflare_ray"] = response.value(forHTTPHeaderField: "CF-Ray") != nil
        guard data.count <= 8 * 1024 * 1024 else { throw DotError.invalidResponse }
        return (data, response)
    }

    private func isolatedSession() -> URLSession {
        let configuration = session.configuration
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }

    private struct BudgetExpired: Error {}

    /// A wall-clock budget for optional preparation and known STOP targets.
    /// Never shorten or automatically repeat a call allocation.
    private func perform(_ request: URLRequest, on session: URLSession, metrics: DotHTTPMetricsCollector,
                         deadline: Duration?) async throws -> (Data, URLResponse) {
        guard let deadline else { return try await session.data(for: request, delegate: metrics) }
        return try await withThrowingTaskGroup(of: HTTPResult.self) { group in
            group.addTask { [session] in
                let (data, response) = try await session.data(for: request, delegate: metrics)
                return HTTPResult(data: data, response: response)
            }
            group.addTask {
                try await Task.sleep(for: deadline)
                throw BudgetExpired()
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
