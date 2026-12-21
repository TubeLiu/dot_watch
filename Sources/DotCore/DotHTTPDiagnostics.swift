import Foundation

/// Registro de red sin datos de la cuenta: qué petición se hizo, qué estado
/// devolvió y por qué camino salió. Nunca guarda la cabecera de autorización,
/// identificadores de la ruta ni el cuerpo de las respuestas.
public final class DotHTTPDiagnostics: @unchecked Sendable {
    public static let shared = DotHTTPDiagnostics()
    private let lock = NSLock()
    private var entries: [[String: Any]] = []

    private var origin: ContinuousClock.Instant?
    public func reset(at start: ContinuousClock.Instant = .now) {
        lock.withLock { origin = start; entries.removeAll() }
    }
    public var snapshot: [[String: Any]] { lock.withLock { entries } }

    func record(_ entry: [String: Any], started: ContinuousClock.Instant) {
        lock.withLock {
            let origin = self.origin ?? started
            guard started >= origin else { return }
            let time = origin.duration(to: started).components
            var entry = entry
            entry["started_ms"] = Int(time.seconds * 1_000 + time.attoseconds / 1_000_000_000_000_000)
            // Record a gap, never infer reuse from a successful HEAD. Only
            // the STOP transaction's own metrics establish actual reuse.
            if entry["request"] as? String == "call_stop",
               entry["session_kind"] as? String == "standard",
               let stop = entry["started_ms"] as? Int {
                var latest = -1
                for previous in entries {
                    guard let name = previous["request"] as? String,
                          ["edge_prepare", "edge_refresh", "stop_pool_warmup"].contains(name),
                          let status = previous["status"] as? Int, (200...299).contains(status),
                          let start = previous["started_ms"] as? Int,
                          let elapsed = previous["elapsed_ms"] as? Int,
                          start + elapsed <= stop, start + elapsed > latest else { continue }
                    latest = start + elapsed
                    entry["previous_voice_request"] = name
                    entry["previous_voice_gap_ms"] = stop - latest
                }
            }
            entries.append(entry)
            if entries.count > 24 { entries.removeFirst(entries.count - 24) }
        }
    }

    /// Attribute only measured, non-overlapping parts of a slow STOP. TLS
    /// and upstream durations are already included in the transaction.
    static func slowStopPhase(_ entry: [String: Any]) -> String? {
        guard entry["request"] as? String == "call_stop",
              let ms = entry["elapsed_ms"] as? Int, ms >= 3000 else { return nil }
        let phases = ["before_send_ms", "send_ms", "wait_first_byte_ms", "wait_unfinished_ms",
                      "receive_ms", "response_to_task_end_ms"]
        for key in phases {
            if let value = entry[key] as? Int, value > ms / 2 { return key }
        }
        return "mixed_or_unknown"
    }

    /// Optional, independently reported intervals. Different server layers
    /// may include each other. Never persist arbitrary header names or text.
    static func serverDurations(_ response: HTTPURLResponse) -> [String: Int] {
        func milliseconds(_ raw: String?) -> Int? {
            guard let token = raw?.trimmingCharacters(in: .whitespaces), !token.isEmpty,
                  token.utf8.count <= 16, token.utf8.allSatisfy({ $0 == 46 || (48...57).contains($0) }),
                  let value = Double(token), (0...120_000).contains(value) else { return nil }
            return Int(value.rounded())
        }
        var values: [String: Int] = [:]
        values["openai_processing_ms"] = milliseconds(response.value(forHTTPHeaderField: "openai-processing-ms"))
        values["envoy_upstream_ms"] = milliseconds(response.value(forHTTPHeaderField: "x-envoy-upstream-service-time"))
        let allowed = ["origin": "origin_ms", "cforigin": "cf_origin_ms", "cfedge": "cf_edge_ms",
                       "app": "app_ms", "backend": "backend_ms", "total": "total_ms"]
        guard let header = response.value(forHTTPHeaderField: "Server-Timing"), header.utf8.count <= 4096 else { return values }
        // Ignore quoted descriptions, including delimiters inside them.
        var quoted = false, escaped = false, item = ""
        for character in header + "," {
            if escaped { escaped = false; continue }
            if quoted && character == "\\" { escaped = true; continue }
            if character == "\"" { quoted.toggle(); item += "?"; continue }
            guard !quoted else { continue }
            guard character == "," else { item.append(character); continue }
            let parts = item.lowercased().components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            item = ""
            guard let first = parts.first, let key = allowed[first], values[key] == nil else { continue }
            let durations = parts.dropFirst().filter { $0.hasPrefix("dur=") }
            if durations.count == 1, let field = durations.first {
                values[key] = milliseconds(String(field.dropFirst(4)))
            }
        }
        return values
    }

    /// Nombre fijo de la petición: la ruta real lleva identificadores de la cuenta.
    static func label(_ url: URL) -> String {
        let path = url.path
        if path.hasPrefix("/backend-api/messaging/rooms/"), path.hasSuffix("/aeon/prepare") { return "context_prepare" }
        if path.hasPrefix("/backend-api/tbo/by-thread/") { return "context_lookup" }
        if path.hasSuffix("/tbo/primary") { return "dot_lookup" }
        if path.contains("/v1/threads/") { return "thread_check" }
        if path == EndpointPolicy.connections.path { return "edge_prepare" }
        if path.hasPrefix(EndpointPolicy.connections.path + "/") { return "edge_refresh" }
        if path.hasSuffix("/attach") { return "call_attach" }
        if path.hasSuffix("/stop") { return "call_stop" }
        if path.hasSuffix("/voice/calls") { return "call_create" }
        return "other"
    }
}

/// Timings for the final HTTP transaction. Connection includes TLS. Waiting
/// for the first byte includes network, proxy and service time together.
struct HTTPTransactionTiming {
    var fetchStart, dnsStart, dnsEnd, connectStart, connectEnd, tlsStart, tlsEnd: Date?
    var requestStart, requestEnd, responseStart, responseEnd: Date?

    func milliseconds(reused: Bool, taskEnd: Date) -> [String: Int] {
        var values: [String: Int] = [:]
        func measure(_ key: String, _ start: Date?, _ end: Date?) {
            guard let start, let end, end >= start else { return }
            values[key] = Int((end.timeIntervalSince(start) * 1000).rounded())
        }
        measure("before_send_ms", fetchStart, requestStart)
        if !reused {
            measure("dns_ms", dnsStart, dnsEnd)
            measure("connect_ms", connectStart, connectEnd)
            measure("tls_ms", tlsStart, tlsEnd)
        }
        measure("send_ms", requestStart, requestEnd)
        if responseStart == nil {
            measure("wait_unfinished_ms", requestEnd, taskEnd)
        } else {
            measure("wait_first_byte_ms", requestEnd, responseStart)
        }
        measure("receive_ms", responseStart, responseEnd)
        return values
    }
}

/// Métricas de la conexión de una sola petición: si pasó por un proxy, el
/// protocolo y el tipo de red. No guarda direcciones ni contenido.
final class DotHTTPMetricsCollector: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var value: [String: Any] = [:]
    var summary: [String: Any] { lock.withLock { value } }

    private let interactive: Bool
    init(interactive: Bool = false) { self.interactive = interactive }

    // Run before resume, preserving URLSession's cancellation, per-task
    // metrics, credential handling and refusal of redirects.
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        if interactive { task.priority = URLSessionTask.highPriority }
    }

    // A per-task delegate can take precedence over the session delegate.
    // Never forward authenticated requests, SDP or identifiers to a redirect.
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let last = metrics.transactionMetrics.last else { return }
        let timing = HTTPTransactionTiming(
            fetchStart: last.fetchStartDate, dnsStart: last.domainLookupStartDate, dnsEnd: last.domainLookupEndDate,
            connectStart: last.connectStartDate, connectEnd: last.connectEndDate,
            tlsStart: last.secureConnectionStartDate, tlsEnd: last.secureConnectionEndDate,
            requestStart: last.requestStartDate, requestEnd: last.requestEndDate,
            responseStart: last.responseStartDate, responseEnd: last.responseEndDate)
        var summary: [String: Any] = [
            "transactions": metrics.transactionMetrics.count,
            "proxy": last.isProxyConnection, "reused_connection": last.isReusedConnection,
            "protocol": last.networkProtocolName ?? "unknown", "cellular": last.isCellular,
            "expensive": last.isExpensive, "constrained": last.isConstrained,
            "milliseconds": Int(metrics.taskInterval.duration * 1000),
        ]
        if interactive { summary["high_priority"] = task.priority >= URLSessionTask.highPriority }
        if let finished = last.responseEndDate, metrics.taskInterval.end >= finished {
            summary["response_to_task_end_ms"] = Int((metrics.taskInterval.end.timeIntervalSince(finished) * 1000).rounded())
        }
        for (key, ms) in timing.milliseconds(reused: last.isReusedConnection, taskEnd: metrics.taskInterval.end) {
            summary[key] = ms
        }
        lock.withLock { value = summary }
    }
}
