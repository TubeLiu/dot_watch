import Foundation
import Synchronization
import WatchWebRTC
import Testing
@testable import DirectWatchLink

@Test func startupSeparatesSystemPathFromMultipleSocketWaits() throws {
    let start = ContinuousClock.now
    var trace = UDPStartupTrace()
    trace.record("system_path", at: start - .milliseconds(500), status: "satisfied")
    trace.record("start", at: start)
    trace.record("waiting", at: start + .milliseconds(10), status: "unsatisfied", reason: "not_available", posix: 50)
    trace.record("waiting", at: start + .milliseconds(15), posix: 50)
    trace.record("udp_path", at: start + .milliseconds(30), status: "satisfied")
    trace.record("preparing", at: start + .milliseconds(60))
    trace.record("waiting", at: start + .milliseconds(110))
    #expect(trace.report(at: start + .milliseconds(120))["waiting_ms"] as? Int == 60)
    trace.record("ready", at: start + .milliseconds(140))
    trace.record("waiting", at: start + .milliseconds(200))
    let data = trace.report()
    #expect(data["wait_count"] as? Int == 2)
    #expect(data["waiting_ms"] as? Int == 80)
    #expect(data["first_wait_ms"] as? Int == 10)
    #expect(data["last_wait_exit_ms"] as? Int == 140)
    #expect(data["ready_ms"] as? Int == 140)
    let rows = try #require(data["events"] as? [[String: Any]])
    #expect(rows.first?["at_ms"] as? Int == -500)
    #expect(rows[2]["posix"] as? Int == 50)
    #expect(JSONSerialization.isValidJSONObject(data))
}

@Test func startupTraceRetainsFinalFailureAndLimitsPathHistory() throws {
    var trace = UDPStartupTrace()
    trace.record("start")
    for _ in 0..<40 { trace.record("system_path") }
    trace.record("failed")
    let data = trace.report()
    let rows = try #require(data["events"] as? [[String: Any]])
    #expect(rows.count == 24 && rows.last?["event"] as? String == "failed")
    #expect(data["omitted"] as? Int == 18)
    #expect(data["ready_ms"] == nil)
    #expect(data["waiting_ms"] as? Int == 0)
}

@Test func noSocketBeforeAnswerOrAfterClose() throws {
    let link = try DirectWatchLink()
    #expect(throws: LinkError.closed) { try link.startDatagrams() }
    link.close()
    #expect(throws: LinkError.closed) { try link.startDatagrams() }
}

@Test func deferredPeerCanEndWhileWaitingForActivationWithoutOpeningUDP() async throws {
    let link = try DirectWatchLink()
    defer { link.close() }
    let answer = try DirectWatchLink().offer.replacingOccurrences(of: "a=setup:actpass", with: "a=setup:passive")
        + "a=candidate:1 1 udp 1 192.0.2.1 12345 typ host\r\n"
    try link.accept(answer, deferDatagrams: true)
    let connecting = Task { try await link.connect() }
    try await Task.sleep(for: .milliseconds(20))
    let wire = try #require(link.diagnostics["wire"] as? [String: Any])
    let trace = try #require(wire["udp_startup"] as? [String: Any])
    #expect(trace["started"] as? Bool != true)
    let milestones = try #require(link.diagnostics["latency_milestones_ms"] as? [String: Int])
    #expect(milestones["udp_started"] == nil)
    link.close()
    await #expect(throws: LinkError.self) { try await connecting.value }
    #expect(throws: LinkError.closed) { try link.startDatagrams() }
}

@Test func datagramReadinessHandlesEarlyNotificationAndFailure() async throws {
    let ready = DatagramReadiness()
    ready.finish(ready: true)
    try await ready.wait()
    let failed = DatagramReadiness()
    failed.finish(ready: false)
    await #expect(throws: LinkError.transport) { try await failed.wait() }
}

@Test func datagramReadinessHonorsCancellationAndTimeout() async throws {
    let pending = DatagramReadiness()
    let waiter = Task { try await pending.wait() }
    await Task.yield()
    waiter.cancel()
    await #expect(throws: CancellationError.self) { try await waiter.value }
    let stalled = DatagramReadiness()
    await #expect(throws: LinkError.timeout) { try await stalled.wait(timeout: .milliseconds(30)) }
}

@Test func hangupSendsOneCompoundGoodbyeForAdvertisedSource() throws {
    let link = try DirectWatchLink()
    defer { link.close() }
    let packet = DirectWatchLink.goodbye
    #expect(packet.count == 32)
    let source = packet[4..<8].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    #expect(link.offer.contains("a=ssrc:\(source) cname:dot\r\n"))
    #expect(Array(packet[0..<4]) == [0x80, 201, 0, 1])
    #expect(Array(packet[8..<12]) == [0x81, 202, 0, 3])
    #expect(packet[12..<16] == packet[4..<8])
    #expect(Array(packet[16..<24]) == [1, 3] + Array("dot".utf8) + [0, 0, 0])
    #expect(Array(packet[24..<28]) == [0x81, 203, 0, 1])
    #expect(packet[28..<32] == packet[4..<8])
}

@Test func shutdownDistinguishesPendingWritesFailureAndTimeout() {
    #expect(LinkHangup.outcome(failed: false, closed: true, pending: 1, expired: false) == nil)
    #expect(LinkHangup.outcome(failed: false, closed: false, pending: 0, expired: false) == nil)
    #expect(LinkHangup.outcome(failed: false, closed: false, pending: 0, expired: true) == .timeout)
    #expect(LinkHangup.outcome(failed: false, closed: true, pending: 1, expired: true) == .timeout)
    #expect(LinkHangup.outcome(failed: true, closed: true, pending: 0, expired: true) == .failed)
    #expect(LinkHangup.outcome(failed: false, closed: true, pending: 0, expired: false) == .drained)
}

@Test func incompleteConnectionCannotReportSuccessfulShutdownOrSendAudio() async throws {
    let link = try DirectWatchLink()
    let result = await link.finishHangup()
    #expect(result.result == .unavailable)
    #expect(result.byeQueued == nil && result.shutdownStarted == nil)
    #expect(!link.healthy)
    #expect(throws: LinkError.closed) { try link.sendOpus(Data([0])) }
    #expect(throws: LinkError.closed) { try link.sendBootstrap(Data([0])) }
    #expect(throws: LinkError.closed) { try link.sendUserHangup() }
    #expect(await link.finishHangup().result == .unavailable)
}

/// Drive two real peers using in-memory datagrams only. No sockets or login.
@Test func peerAuthenticatesGoodbyeAndBothSidesCompleteShutdown() async throws {
    let a = try WebRTCCertificate.generateSelfSigned()
    let b = try WebRTCCertificate.generateSelfSigned()
    let config = try WebRTCMediaConfiguration(rtpPayloadTypes: [111], allowsReducedSizeRTCP: true)
    let outbound = Mutex<[[UInt8]]>([]), inbound = Mutex<[[UInt8]]>([])
    let client = try WebRTCConnection.asClient(certificate: a, remoteFingerprint: b.fingerprint,
        mediaConfiguration: config, sendHandler: { packet in
            outbound.withLock { $0.append(packet) }; return .success(())
        })
    let peer = try WebRTCConnection.asServer(certificate: b, remoteFingerprint: a.fingerprint,
        mediaConfiguration: config, sendHandler: { packet in
            inbound.withLock { $0.append(packet) }; return .success(())
        })
    defer { client.close(); peer.close() }
    let received = Mutex(false)
    try peer.setRTCPHandler { packet in
        received.withLock { $0 = packet.layout.packetLayouts.count == 3 && packet.bytes == DirectWatchLink.goodbye }
    }.get()
    func exchange() throws {
        for _ in 0..<60 {
            let sent = outbound.withLock { q in defer { q.removeAll() }; return q }
            for packet in sent where !peer.state.isTerminal { try peer.receive(packet) }
            let replies = inbound.withLock { q in defer { q.removeAll() }; return q }
            for packet in replies where !client.state.isTerminal { try client.receive(packet) }
            if sent.isEmpty && replies.isEmpty { break }
        }
    }
    try peer.start()
    try client.start()
    try exchange()
    try #require(client.state == .connected && peer.state == .connected)
    let events = try peer.claimDataChannelEvents()
    let channel = try client.openDataChannel(label: "oai-events")
    try exchange()
    var control = VoiceControlChannel(id: channel.id)
    let start = Data(#"{"type":"application.event","event":{"type":"application.call.bootstrap","app":{"product":"dot"},"app_prewarm":{"dot_id":"fixture","timezone":"UTC"}}}"#.utf8)
    #expect(control.reserve(.userHangup) == nil)
    #expect(control.reserve(.bootstrap(Data())) == nil)
    #expect(control.reserve(.bootstrap(Data(repeating: 1, count: 4097))) == nil)
    let bootstrap = VoiceControlChannel.Message.bootstrap(start)
    let first = control.reserve(bootstrap)
    let firstID = try #require(first)
    try bootstrap.send(on: firstID, via: client)
    #expect(control.reserve(bootstrap) == nil)
    try exchange()
    let end = VoiceControlChannel.Message.userHangup
    let last = control.reserve(end)
    let lastID = try #require(last)
    #expect(firstID == channel.id && lastID == firstID)
    try end.send(on: lastID, via: client)
    #expect(control.reserve(end) == nil)
    #expect(control.reserve(bootstrap) == nil)
    try client.sendRTCP(DirectWatchLink.goodbye)
    try client.shutdown()
    #expect(client.state == .closing)
    try exchange()
    guard case .opened(let remote, .remote) = try await events.next() else {
        Issue.record("Missing open on receiving peer"); return
    }
    #expect(remote.label == "oai-events" && remote.id == firstID)
    let expected = [start, Data(#"{"type":"application.event","event":{"type":"application.call.user_hangup"}}"#.utf8)]
    for frame in expected {
        guard case .message(let id, let generation, let bytes) = try await events.next() else {
            Issue.record("Missing control event before SCTP shutdown"); return
        }
        #expect(id == remote.id && generation == remote.generation && Data(bytes) == frame)
    }
    #expect(received.withLock { $0 })
    #expect(client.state == .closed && peer.state == .closed)
}

@Test func activationWindowIgnoresAudioAndUnrelatedTraffic() {
    let origin = ContinuousClock.now
    var trace = ActivationTraffic()
    trace.record(23, outgoing: true, at: origin)
    #expect(trace.report.isEmpty)
    trace.begin(at: origin)
    trace.record(23, outgoing: false, at: origin)
    trace.record(128, outgoing: true, at: origin)
    trace.record(23, outgoing: true, at: origin + .milliseconds(1))
    trace.didProcess(at: origin + .milliseconds(2))
    trace.record(23, outgoing: false, at: origin + .milliseconds(48))
    trace.record(23, outgoing: true, at: origin + .milliseconds(5010))
    trace.end(at: origin + .seconds(5))
    trace.record(23, outgoing: true, at: origin + .seconds(6))
    #expect(trace.report == ["outbound_count": 1, "inbound_count": 1, "first_out_ms": 1,
                             "last_out_ms": 1, "first_in_ms": 48, "first_out_processed_ms": 2, "session_start_ms": 5000])
}
