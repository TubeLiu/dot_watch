import Foundation
import Testing
@testable import DotCore

struct HTTPTransactionTimingTests {
    @Test func previousPoolActivityIsSeparateFromStopReuse() throws {
        let diagnostics = DotHTTPDiagnostics()
        let now = ContinuousClock.now
        diagnostics.reset(at: now)
        for (request, offset, status) in [("edge_refresh", 0, 200), ("stop_pool_warmup", 2000, 204),
                                          ("stop_pool_warmup", 2500, 429), ("thread_check", 2800, 200)] {
            diagnostics.record(["request": request, "status": status, "elapsed_ms": 150],
                               started: now + .milliseconds(offset))
        }
        diagnostics.record(["request": "call_stop", "session_kind": "standard", "reused_connection": false],
                           started: now + .seconds(3))
        let stop = try #require(diagnostics.snapshot.last)
        #expect(stop["previous_voice_gap_ms"] as? Int == 850)
        #expect(stop["previous_voice_request"] as? String == "stop_pool_warmup")
        #expect(stop["reused_connection"] as? Bool == false)
        diagnostics.record(["request": "call_stop", "session_kind": "isolated"], started: now + .seconds(4))
        #expect(diagnostics.snapshot.last?["previous_voice_gap_ms"] == nil)
    }

    @Test func interactiveTaskHasHigherPriorityBeforeResume() throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "https://example.invalid"))
        for interactive in [false, true] {
            let task = session.dataTask(with: url)
            let initial = task.priority
            let metrics = DotHTTPMetricsCollector(interactive: interactive)
            metrics.urlSession(session, didCreateTask: task)
            #expect(task.priority == (interactive ? URLSessionTask.highPriority : initial))
            #expect(task.state == .suspended)
            task.cancel()
        }
    }

    @Test func slowStopOnlyCountsDominantNonOverlappingMeasurements() {
        func phase(_ ms: Int, _ key: String, _ value: Int, request: String = "call_stop") -> String? {
            DotHTTPDiagnostics.slowStopPhase(["request":request, "elapsed_ms":ms, key:value])
        }
        #expect(phase(6751, "wait_first_byte_ms", 6272) == "wait_first_byte_ms")
        #expect(phase(1855, "wait_first_byte_ms", 1320) == nil)
        #expect(phase(15000, "wait_unfinished_ms", 14600) == "wait_unfinished_ms")
        #expect(phase(4000, "before_send_ms", 3150) == "before_send_ms")
        #expect(phase(4000, "tls_ms", 3150) == "mixed_or_unknown")
        #expect(phase(4000, "receive_ms", 2000) == "mixed_or_unknown")
        #expect(phase(6751, "wait_first_byte_ms", 6272, request: "dot_lookup") == nil)
    }

    @Test func keepsOnlyAllowlistedNumericServerDurations() throws {
        let url = try #require(URL(string: "https://example.invalid"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [
            "OpenAI-Processing-Ms": "8700.5", "X-Envoy-Upstream-Service-Time": "8952",
            "Server-Timing": #"cfOrigin;dur=9012.1, app;desc="private, total;dur=456, origin;dur=12";dur=8901, private;dur=999"#
        ]))
        #expect(DotHTTPDiagnostics.serverDurations(response) == ["openai_processing_ms": 8701, "envoy_upstream_ms": 8952,
                                                                "cf_origin_ms": 9012, "app_ms": 8901])
        let invalid = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [
            "OpenAI-Processing-Ms": "nan", "X-Envoy-Upstream-Service-Time": "-3",
            "Server-Timing": "private;dur=1, origin;dur=12345678, total;dur=3;dur=2, cfEdge;dur=1e7, app;desc=private"
        ]))
        #expect(DotHTTPDiagnostics.serverDurations(invalid).isEmpty)
    }

    @Test func separatesSendWaitAndReceiveWithoutDoubleCountingTLS() {
        let base = Date(timeIntervalSinceReferenceDate: 100)
        func at(_ ms: Int) -> Date { base.addingTimeInterval(Double(ms) / 1_000) }
        let timing = HTTPTransactionTiming(fetchStart: base, dnsStart: base, dnsEnd: at(5),
            connectStart: at(5), connectEnd: at(100), tlsStart: at(30), tlsEnd: at(99),
            requestStart: at(110), requestEnd: at(115), responseStart: at(4115), responseEnd: at(4125))
        let result = timing.milliseconds(reused: false, taskEnd: at(4130))
        #expect(result == ["before_send_ms": 110, "dns_ms": 5, "connect_ms": 95, "tls_ms": 69,
                           "send_ms": 5, "wait_first_byte_ms": 4000, "receive_ms": 10])
        let reused = timing.milliseconds(reused: true, taskEnd: at(4130))
        #expect(reused["connect_ms"] == nil && reused["tls_ms"] == nil && reused["dns_ms"] == nil)
        #expect(reused["wait_first_byte_ms"] == 4000)
    }

    @Test func separatesTimeoutFromCompletedWaitAndOmitsInvalidDurations() {
        let start = Date()
        let timing = HTTPTransactionTiming(requestStart: start.addingTimeInterval(1), requestEnd: start)
        #expect(timing.milliseconds(reused: false, taskEnd: start.addingTimeInterval(5)) == ["wait_unfinished_ms": 5000])
        #expect(HTTPTransactionTiming().milliseconds(reused: false, taskEnd: start).isEmpty)
    }
}
