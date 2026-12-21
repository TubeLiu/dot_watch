import Foundation
import Network
import Synchronization
import WatchWebRTC
import Logging

public enum LinkError: String, Error { case invalidAnswer, unsupportedCandidate, network, timeout, transport, closed }

public struct WatchOpusPacket: Sendable {
    public let sequence: UInt16
    public let timestamp: UInt32
    public let payload: Data
}

struct VoiceControlChannel: Sendable {
    enum Message: Sendable {
        case bootstrap(Data), userHangup

        func send(on id: UInt16, via connection: WebRTCConnection) throws {
            let frame: Data
            switch self {
            case .bootstrap(let data): frame = data
            case .userHangup:
                frame = Data(#"{"type":"application.event","event":{"type":"application.call.user_hangup"}}"#.utf8)
            }
            try connection.send([UInt8](frame), on: id, binary: false)
        }
    }

    private enum Phase { case open, submitted, ended }
    private var phase = Phase.open
    private let id: UInt16
    init(id: UInt16) { self.id = id }

    mutating func reserve(_ message: Message) -> UInt16? {
        switch (phase, message) {
        case (.open, .bootstrap(let data)) where !data.isEmpty && data.count <= 4096: phase = .submitted
        case (.submitted, .userHangup): phase = .ended
        default: return nil
        }
        return id
    }
}

/// Authenticated UDP WebRTC adapter. Audio capture and session ownership stay
/// with the app; this adapter never stores credentials or microphone samples.
public final class DirectWatchLink: Sendable {
    static let audioSSRC: UInt32 = 7_321_664
    private let clockStart = ContinuousClock.now
    private var now: Duration { clockStart.duration(to: .now) }
    private let certificate: WebRTCCertificate
    private let credentials = ICECredentials()
    private let logger = Logger(label: "dot-watch-probe", factory: { _ in SwiftLogNoOpLogHandler() })
    private struct State: Sendable {
        var wire: DatagramWire?
        var datagramsStarted = false
        var connection: WebRTCConnection?
        var channelOpen = false
        var control: VoiceControlChannel?
        var eventCount = 0
        var rtpPackets = 0
        var markerSeen = false
        var sentPackets = 0
        var eventTask: Task<Void, Never>?
        var consentTask: Task<Void, Never>?
        var consent: ICEConsent?
        var failureCode = "none"
        var connectedAt: Duration?
        var milestones: [String: Int] = [:]
        var closed = false
        var draining = false
        var audioHandler: (@Sendable (WatchOpusPacket) -> Void)?
        var eventHandler: (@Sendable (Data) -> Void)?
        var sequence = UInt16.random(in: 0...UInt16.max)
        var timestamp = UInt32.random(in: 0...UInt32.max)
        var firstPacket = true
        var remoteSSRC: UInt32?
    }
    private let state = Mutex(State())

    public init() throws {
        certificate = try WebRTCCertificate.generateSelfSigned()
        mark("certificate_ready")
    }

    private func mark(_ label: String, at instant: ContinuousClock.Instant = .now) {
        let time = clockStart.duration(to: instant).components
        state.withLock { $0.milestones[label] = Int(time.seconds * 1_000 + time.attoseconds / 1_000_000_000_000_000) }
    }

    public var offer: String {
        let transport = [
            "a=ice-ufrag:\(credentials.localUfrag)", "a=ice-pwd:\(credentials.localPassword)",
            "a=fingerprint:\(certificate.fingerprint.sdpFormat)", "a=setup:actpass",
        ]
        let lines = ["v=0", "o=- 7321664 1 IN IP4 127.0.0.1", "s=-", "t=0 0",
                     "a=group:BUNDLE 0 1", "a=msid-semantic: WMS dot"] +
            ["m=audio 9 UDP/TLS/RTP/SAVPF 111", "c=IN IP4 0.0.0.0"] + transport +
            ["a=mid:0", "a=sendrecv", "a=rtcp-mux", "a=rtcp-rsize", "a=rtpmap:111 opus/48000/2",
             "a=fmtp:111 minptime=10;useinbandfec=1", "a=msid:dot microphone", "a=ssrc:\(Self.audioSSRC) cname:dot"] +
            ["m=application 9 UDP/DTLS/SCTP webrtc-datachannel", "c=IN IP4 0.0.0.0"] + transport +
            ["a=mid:1", "a=sctp-port:5000", "a=max-message-size:65536"]
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    public func accept(_ answer: String, deferDatagrams: Bool = false) throws {
        let parsed = try Answer(answer)
        let wire = DatagramWire(host: parsed.host, port: parsed.port)
        let ice = ICECredentials(localUfrag: credentials.localUfrag, localPassword: credentials.localPassword,
                                 remoteUfrag: parsed.ufrag, remotePassword: parsed.password)
        let config = try WebRTCMediaConfiguration(rtpPayloadTypes: [111], allowsReducedSizeRTCP: true)
        let connection: WebRTCConnection
        if parsed.remoteActive {
            connection = try WebRTCConnection.asServer(certificate: certificate,
                remoteFingerprint: parsed.fingerprint, iceConfiguration: .controlling(credentials: ice),
                mediaConfiguration: config, sendHandler: { wire.send(consume $0) }, logger: logger)
        } else {
            connection = try WebRTCConnection.asClient(certificate: certificate,
                remoteFingerprint: parsed.fingerprint, iceConfiguration: .controlling(credentials: ice),
                mediaConfiguration: config, sendHandler: { wire.send(consume $0) }, logger: logger)
        }
        connection.setRemoteICECredentials(ufrag: parsed.ufrag, password: parsed.password)
        connection.setRTPHandler { [weak self] packet in
            guard packet.bytes.count >= 12, !packet.payload.isEmpty, packet.payload.count <= 1275 else { return }
            let ssrc = packet.bytes[8..<12].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            let handler = self?.state.withLock { value -> (@Sendable (WatchOpusPacket) -> Void)? in
                guard !value.closed, !value.draining else { return nil }
                guard value.remoteSSRC == nil || value.remoteSSRC == ssrc else { return nil }
                value.remoteSSRC = ssrc
                value.rtpPackets += 1
                return value.audioHandler
            }
            let sequence = UInt16(packet.bytes[2]) << 8 | UInt16(packet.bytes[3])
            let timestamp = packet.bytes[4..<8].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            handler?(WatchOpusPacket(sequence: sequence, timestamp: timestamp, payload: Data(packet.payload)))
        }
        wire.setReceiver { [weak self, weak connection] data in
            guard let self else { return }
            let received = self.state.withLock { value -> ICEConsent.Incoming in
                guard !value.closed else { return .discard }
                return value.consent?.receive(Array(data), at: self.now) ?? .forward
            }
            switch received {
            case .discard: return
            case .reply(let bytes):
                if case .failure = wire.send(bytes) { self.recordFailure("consent_send_failed") }
            case .forward:
                do { try connection?.receive(data, remoteAddress: parsed.remoteEndpoint) }
                catch {
                    // Late UDP after a completed shutdown must not cancel the
                    // final outbound SCTP datagram while it is still queued.
                    if connection?.state == .closed, self.state.withLock({ $0.draining }) { return }
                    self.recordFailure(Self.safeCode(error)); wire.close()
                }
            }
        }
        let accepted = state.withLock { value in
            guard !value.closed, value.connection == nil else { return false }
            value.connection = connection
            value.wire = wire
            value.consent = ICEConsent(localUfrag: credentials.localUfrag, localPassword: credentials.localPassword,
                remoteUfrag: parsed.ufrag, remotePassword: parsed.password,
                remoteAddress: Array(parsed.remoteEndpoint.prefix(4)), remotePort: parsed.port.rawValue)
            return true
        }
        guard accepted else { connection.close(); wire.close(); throw LinkError.closed }
        if !deferDatagrams { _ = try startDatagrams() }
    }

    /// Only the peer that owns this answer can start its socket, once.
    /// A deferred peer may already have a readiness waiter when it starts.
    @discardableResult public func startDatagrams() throws -> ContinuousClock.Instant {
        guard let wire = state.withLock({ value -> DatagramWire? in
            guard !value.closed, !value.datagramsStarted, let wire = value.wire else { return nil }
            value.datagramsStarted = true
            return wire
        }) else { throw LinkError.closed }
        let instant = wire.start()
        mark("udp_started", at: instant)
        return instant
    }

    public func connect() async throws {
        guard let (wire, connection) = state.withLock({ value -> (DatagramWire, WebRTCConnection)? in
            guard let wire = value.wire, let connection = value.connection else { return nil }
            return (wire, connection)
        }) else { throw LinkError.closed }
        try await wire.waitForReady()
        mark("udp_ready")
        try await connection.establishICEConnectivity(timeout: .seconds(10))
        mark("ice_ready")
        state.withLock { $0.consent?.start(at: now) }
        startConsentChecks(wire: wire)
        if connection.state == .new || connection.state == .connecting { try connection.start() }
        try await wait { connection.state == .connected }
        guard connection.remoteFingerprint != nil, connection.isMediaReady else { throw LinkError.transport }
        mark("dtls_media_ready")
        let consumer = try connection.claimDataChannelEvents()
        // Only this local channel may carry the call's readiness signal.
        let events = try connection.openDataChannel(label: "oai-events")
        let task = Task { [weak self] in
            do {
                while let event = try await consumer.next() {
                    switch event {
                    case .opened(let channel, let direction):
                        guard direction == .local, channel.id == events.id, channel.generation == events.generation else { continue }
                        self?.state.withLock {
                            guard !$0.closed, !$0.draining, $0.control == nil else { return }
                            $0.control = VoiceControlChannel(id: channel.id)
                            $0.channelOpen = true
                        }
                    case .message(let id, let generation, let payload):
                        guard id == events.id, generation == events.generation else { continue }
                        let containsMarker = String(bytes: payload, encoding: .utf8)?.lowercased().contains("marigold") == true
                        let handler = self?.state.withLock { value -> (@Sendable (Data) -> Void)? in
                            guard !value.closed, !value.draining else { return nil }
                            value.eventCount += 1; value.markerSeen = value.markerSeen || containsMarker
                            return value.eventHandler
                        }
                        if payload.count <= 64 * 1024 { handler?(Data(payload)) }
                    case .closed(let event):
                        guard event.channelID == events.id, event.generation == events.generation else { continue }
                        self?.state.withLock {
                            $0.channelOpen = false
                            if !$0.closed, !$0.draining, $0.failureCode == "none" { $0.failureCode = "data_channel_closed" }
                        }
                    }
                }
                self?.state.withLock {
                    $0.channelOpen = false
                    if !$0.closed, !$0.draining, $0.failureCode == "none" { $0.failureCode = "event_stream_ended" }
                }
            } catch {
                self?.recordFailure(Self.safeCode(error))
                self?.state.withLock { $0.channelOpen = false }
            }
        }
        state.withLock { $0.eventTask = task }
        try await wait { self.state.withLock { $0.channelOpen } }
        state.withLock { $0.connectedAt = now }
        mark("data_channel_ready")
    }

    /// One bootstrap and at most one user hangup on the same local channel.
    /// Reserve the send before handing it to SCTP. An ambiguous failure must
    /// not trigger another bootstrap. Never hold the state mutex across I/O.
    public func sendBootstrap(_ frame: Data) throws {
        let wire = state.withLock { $0.wire }
        wire?.beginActivation()
        try sendControl(.bootstrap(frame))
    }

    public func finishActivation(at received: ContinuousClock.Instant) {
        let wire = state.withLock { $0.wire }
        wire?.finishActivation(at: received)
    }
    public func sendUserHangup() throws { try sendControl(.userHangup) }

    private func sendControl(_ message: VoiceControlChannel.Message) throws {
        let outgoing = state.withLock { value -> (WebRTCConnection, UInt16)? in
            value.consent?.expire(at: now)
            guard !value.closed, !value.draining, value.channelOpen, value.consent?.usable == true,
                  value.failureCode == "none", let connection = value.connection, connection.state == .connected,
                  value.wire?.failed == false, let id = value.control?.reserve(message) else { return nil }
            return (connection, id)
        }
        guard let (connection, id) = outgoing else { throw LinkError.closed }
        do { try message.send(on: id, via: connection) }
        catch { recordFailure("control_send_failed"); throw LinkError.transport }
    }

    public func setHandlers(audio: @escaping @Sendable (WatchOpusPacket) -> Void,
                            event: @escaping @Sendable (Data) -> Void) {
        state.withLock { if !$0.closed && !$0.draining { $0.audioHandler = audio; $0.eventHandler = event } }
    }

    /// One live 20 ms packet. Caller serializes encoding/pacing and drops stale
    /// microphone input; this adapter never queues or persists an audio sample.
    public func sendOpus(_ payload: Data) throws {
        guard !payload.isEmpty, payload.count <= 1275 else { throw LinkError.transport }
        let context = state.withLock { value -> (WebRTCConnection, UInt16, UInt32, Bool)? in
            value.consent?.expire(at: now)
            guard !value.closed, !value.draining, value.channelOpen, value.consent?.usable == true,
                  let connection = value.connection else { return nil }
            let result = (connection, value.sequence, value.timestamp, value.firstPacket)
            value.sequence &+= 1; value.timestamp &+= 960; value.firstPacket = false
            return result
        }
        guard let (connection, sequence, timestamp, first) = context else { throw LinkError.closed }
        func bytes(_ value: UInt32) -> [UInt8] {
            [UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
             UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
        }
        var packet: [UInt8] = [0x80, first ? 0xef : 0x6f, UInt8(truncatingIfNeeded: sequence >> 8), UInt8(truncatingIfNeeded: sequence)]
        packet += bytes(timestamp) + bytes(Self.audioSSRC) + Array(payload)
        try connection.sendRTP(packet)
        state.withLock { if !$0.closed { $0.sentPackets += 1 } }
    }

    /// Bounded synthetic Opus packets only. No microphone is opened by this probe.
    public func sendSyntheticOpus(_ packets: [Data]) async throws {
        guard packets.count <= 1500, packets.allSatisfy({ !$0.isEmpty && $0.count <= 1200 }),
              let connection = state.withLock({ $0.connection }),
              state.withLock({ $0.channelOpen && !$0.closed }) else { throw LinkError.transport }
        var sequence = UInt16.random(in: 0...UInt16.max)
        var timestamp = UInt32.random(in: 0...UInt32.max)
        func bytes(_ value: UInt32) -> [UInt8] { [UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)] }
        for (index, payload) in packets.enumerated() {
            guard healthy else { throw LinkError.closed }
            var packet: [UInt8] = [0x80, index == 0 ? 0xef : 0x6f, UInt8(truncatingIfNeeded: sequence >> 8), UInt8(truncatingIfNeeded: sequence)]
            packet += bytes(timestamp) + bytes(Self.audioSSRC) + Array(payload)
            try connection.sendRTP(packet)
            state.withLock { $0.sentPackets += 1 }
            sequence &+= 1; timestamp &+= 960
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    public var evidence: [String: Int] { state.withLock {
        ["authenticated_rtp_packets": $0.rtpPackets, "sent_rtp_packets": $0.sentPackets,
         "data_events": $0.eventCount, "data_channel_open": $0.channelOpen ? 1 : 0,
         "synthetic_marker_in_events": $0.markerSeen ? 1 : 0]
    } }
    public var phase: String { state.withLock { $0.connection?.state.label ?? "uninitialized" } }
    public var healthy: Bool { state.withLock {
        $0.consent?.expire(at: now)
        if $0.consent?.expired == true, $0.failureCode == "none" { $0.failureCode = "consent_expired" }
        return !$0.closed && !$0.draining && $0.channelOpen && $0.failureCode == "none" && $0.consent?.usable == true &&
        $0.connection?.state == .connected && $0.wire?.failed != true
    } }

    /// Fixed labels and numbers only. Never return SDP, endpoint addresses,
    /// certificate bytes, ICE passwords, transaction IDs or event payloads.
    public var diagnostics: [String: Any] {
        let current = now
        let snapshot = state.withLock { value in
            (value.connection, value.wire, value.failureCode, value.channelOpen, value.consent, value.connectedAt, value.milestones)
        }
        let wire = snapshot.1?.diagnostics ?? [:]
        let age = snapshot.5.map { current - $0 } ?? .zero
        return ["latency_milestones_ms": snapshot.6,
                "failure_code": snapshot.2,
                "protocol_failure": snapshot.0?.terminalFailure.map(Self.safeCode) ?? "none",
                "connection_state": snapshot.0?.state.label ?? "uninitialized",
                "data_channel_open": snapshot.3,
                "connected_milliseconds": max(0, age.components.seconds * 1000 + age.components.attoseconds / 1_000_000_000_000_000),
                "consent_requests": snapshot.4?.requests ?? 0,
                "consent_responses": snapshot.4?.responses ?? 0,
                "consent_peer_replies": snapshot.4?.peerReplies ?? 0,
                "consent_invalid_responses": snapshot.4?.invalidResponses ?? 0,
                "consent_expired": snapshot.4?.expired ?? false,
                "consent_revoked": snapshot.4?.revoked ?? false,
                "consent_age_milliseconds": snapshot.4?.ageMilliseconds(at: current) ?? 0,
                "wire": wire]
    }

    private func startConsentChecks(wire: DatagramWire) {
        let task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let action = self.state.withLock { value -> ([UInt8]?, Bool) in
                    guard !value.closed else { return (nil, true) }
                    let bytes = value.consent?.poll(at: self.now, interval: .milliseconds(Int.random(in: 4000...6000)))
                    if value.consent?.expired == true || value.consent?.revoked == true {
                        if value.failureCode == "none" {
                            value.failureCode = value.consent?.revoked == true ? "consent_revoked" : "consent_expired"
                        }
                        return (nil, true)
                    }
                    return (bytes, false)
                }
                if action.1 {
                    let connection = self.state.withLock { $0.connection }
                    connection?.close(); wire.close(); return
                }
                if let bytes = action.0, case .failure = wire.send(bytes) {
                    self.recordFailure("consent_send_failed"); return
                }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
        let accepted = state.withLock { value in
            guard !value.closed else { return false }
            value.consentTask = task; return true
        }
        if !accepted { task.cancel() }
    }

    private func recordFailure(_ code: String) {
        state.withLock { if !$0.closed, $0.failureCode == "none" { $0.failureCode = code } }
    }

    private static func safeCode(_ error: Error) -> String {
        guard let error = error as? WebRTCError else { return "protocol_error" }
        switch error {
        case .iceFailed: return "ice_failed"
        case .dtlsHandshakeFailed: return "dtls_failed"
        case .sctpWireFailed: return "sctp_wire_failed"
        case .sctpProtocolFailed: return "sctp_protocol_failed"
        case .dataChannelFailed: return "data_channel_failed"
        case .dataChannelEventBufferExceeded: return "event_count_limit"
        case .dataChannelEventByteBufferExceeded: return "event_byte_limit"
        case .dataChannelEventStreamTerminated: return "event_stream_terminated"
        case .datagramSendFailed: return "datagram_send_failed"
        case .mediaProtectionFailed: return "media_protection_failed"
        case .closed: return "protocol_closed"
        default: return "protocol_error"
        }
    }

    /// End an established call after capture and media delivery are gated.
    /// Only protocol traffic can drain. HTTP STOP independently owns release.
    public func finishHangup() async -> LinkHangup {
        let start = ContinuousClock.now
        let context = state.withLock { value -> (WebRTCConnection, DatagramWire, Bool)? in
            value.consent?.expire(at: now)
            guard !value.closed, !value.draining, value.channelOpen, value.consent?.usable == true,
                  value.failureCode == "none", let connection = value.connection, let wire = value.wire,
                  connection.state == .connected, !wire.failed else { return nil }
            value.draining = true
            value.audioHandler = nil; value.eventHandler = nil
            return (connection, wire, value.sentPackets > 0)
        }
        defer { close() }
        guard let (connection, wire, sentAudio) = context else {
            return LinkHangup(start: start, result: .unavailable)
        }
        var report = LinkHangup(start: start, result: .failed)
        if sentAudio {
            do {
                try connection.sendRTCP(Self.goodbye)
                report.byeQueued = .now
            } catch { report.byeRejected = true }
        }
        do {
            try connection.shutdown()
            report.shutdownStarted = .now
        } catch { report.finished = .now; return report }
        // The final SCTP response is queued on NWConnection asynchronously.
        // A local cancel is never counted as a protocol close.
        let deadline = start.advanced(by: .milliseconds(650))
        var observedClosed = false
        while true {
            let phase = connection.state
            let usable = state.withLock { value in
                value.consent?.expire(at: now)
                return !value.closed && value.consent?.usable == true
            }
            if let result = LinkHangup.outcome(failed: !usable || wire.failed || (phase.isTerminal && phase != .closed),
                                               closed: observedClosed && phase == .closed, pending: wire.pending,
                                               expired: .now >= deadline || Task.isCancelled) {
                report.result = result
                report.finished = .now
                return report
            }
            observedClosed = phase == .closed
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// RFC 3550 compound packet for the same SSRC/CNAME advertised in the SDP.
    /// Empty receiver report, padded SDES CNAME, then one BYE without a reason.
    static var goodbye: [UInt8] {
        let source = withUnsafeBytes(of: audioSSRC.bigEndian) { Array($0) }
        var packet: [UInt8] = [0x80, 201, 0, 1] + source
        packet += [0x81, 202, 0, 3] + source
        packet += [1, 3, 100, 111, 116, 0, 0, 0]
        packet += [0x81, 203, 0, 1] + source
        return packet
    }

    public func close() {
        let cleanup = state.withLock { value in
            value.closed = true
            value.channelOpen = false
            let owned = (value.connection, value.wire, value.eventTask, value.consentTask)
            value.connection = nil; value.wire = nil; value.eventTask = nil
            value.consentTask = nil; value.consent = nil
            value.audioHandler = nil; value.eventHandler = nil
            return owned
        }
        cleanup.2?.cancel(); cleanup.3?.cancel(); cleanup.0?.close(); cleanup.1?.close()
    }

    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !predicate() {
            if state.withLock({ $0.closed || $0.failureCode != "none" || $0.connection?.state.isTerminal == true || $0.wire?.failed == true }) { throw LinkError.transport }
            if ContinuousClock.now >= deadline { throw LinkError.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// Protocol shutdown is independent of service-side call ownership.
public struct LinkHangup: Sendable {
    public enum Result: String, Sendable { case unavailable, failed, drained, timeout }
    public let start: ContinuousClock.Instant
    public fileprivate(set) var result: Result
    public fileprivate(set) var byeQueued: ContinuousClock.Instant?
    public fileprivate(set) var byeRejected = false
    public fileprivate(set) var shutdownStarted: ContinuousClock.Instant?
    public fileprivate(set) var finished: ContinuousClock.Instant?

    static func outcome(failed: Bool, closed: Bool, pending: Int, expired: Bool) -> Result? {
        if failed { return .failed }
        if closed && pending == 0 { return .drained }
        return expired ? .timeout : nil
    }
}

private struct Answer {
    let host: NWEndpoint.Host
    let port: NWEndpoint.Port
    let fingerprint: CertificateFingerprint
    let ufrag: String
    let password: String
    let remoteActive: Bool
    let remoteEndpoint: Data

    init(_ sdp: String) throws {
        guard sdp.utf8.count < 128 * 1024 else { throw LinkError.invalidAnswer }
        let lines = sdp.components(separatedBy: .newlines)
        func attribute(_ prefix: String) throws -> String {
            let matches = Set(lines.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) })
            guard matches.count == 1, let value = matches.first, !value.isEmpty else { throw LinkError.invalidAnswer }
            return value
        }
        ufrag = try attribute("a=ice-ufrag:")
        password = try attribute("a=ice-pwd:")
        let role = try attribute("a=setup:")
        guard role == "active" || role == "passive" else { throw LinkError.invalidAnswer }
        remoteActive = role == "active"
        let digest = try attribute("a=fingerprint:sha-256 ").split(separator: ":")
        let bytes = digest.compactMap { UInt8($0, radix: 16) }
        guard digest.count == 32, bytes.count == 32 else { throw LinkError.invalidAnswer }
        fingerprint = CertificateFingerprint.fromDigest(bytes)
        guard lines.contains(where: { $0.lowercased() == "a=rtpmap:111 opus/48000/2" }),
              lines.contains("a=rtcp-mux") else { throw LinkError.invalidAnswer }
        // This initial probe supports public IPv4 UDP candidates only. No DNS,
        // private-network routing or silent fallback to prevalidated ICE.
        var endpoint: (NWEndpoint.Host, NWEndpoint.Port)?
        for line in lines where line.hasPrefix("a=candidate:") {
            let fields = line.split(separator: " ")
            guard fields.count >= 8, fields[1] == "1", fields[2].lowercased() == "udp",
                  let address = IPv4Address(String(fields[4])),
                  let rawPort = UInt16(fields[5]), rawPort > 0,
                  let port = NWEndpoint.Port(rawValue: rawPort) else { continue }
            let octets = Array(address.rawValue)
            guard octets[0] > 0, octets[0] < 224, octets[0] != 10, octets[0] != 127,
                  !(octets[0] == 169 && octets[1] == 254),
                  !(octets[0] == 172 && (16...31).contains(octets[1])),
                  !(octets[0] == 192 && octets[1] == 168),
                  !(octets[0] == 100 && (64...127).contains(octets[1])) else { continue }
            endpoint = (.ipv4(address), port); break
        }
        guard let endpoint else { throw LinkError.unsupportedCandidate }
        host = endpoint.0; port = endpoint.1
        guard case .ipv4(let address) = host else { throw LinkError.unsupportedCandidate }
        remoteEndpoint = address.rawValue + Data([UInt8(port.rawValue >> 8), UInt8(truncatingIfNeeded: port.rawValue)])
    }
}

/// Timing only. A DTLS application record can contain SCTP control traffic.
/// It is evidence of activity, never proof that the service accepted bootstrap.
struct ActivationTraffic: Sendable {
    private var start: ContinuousClock.Instant?
    private var finish: ContinuousClock.Instant?
    private var outbound: [ContinuousClock.Instant] = []
    private var inbound: [ContinuousClock.Instant] = []
    private var processed: ContinuousClock.Instant?
    mutating func begin(at now: ContinuousClock.Instant = .now) {
        if start == nil { start = now }
    }
    mutating func end(at time: ContinuousClock.Instant) { if finish == nil { finish = time } }
    @discardableResult mutating func record(_ type: UInt8?, outgoing: Bool, at time: ContinuousClock.Instant = .now) -> Bool {
        guard type == 23, let start, time >= start, finish == nil else { return false }
        if outgoing {
            guard outbound.count < 64 else { return false }
            outbound.append(time)
            return outbound.count == 1
        }
        if let sent = outbound.first, time >= sent, inbound.count < 64 { inbound.append(time) }
        return false
    }
    mutating func didProcess(at time: ContinuousClock.Instant = .now) { processed = time }
    var report: [String: Int] {
        guard let start else { return [:] }
        let sent = outbound.filter { $0 <= (finish ?? .now) }
        let received = inbound.filter { $0 <= (finish ?? .now) }
        func ms(_ instant: ContinuousClock.Instant) -> Int {
            let d = start.duration(to: instant).components
            return Int(d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000)
        }
        var values = ["outbound_count": sent.count, "inbound_count": received.count]
        values["first_out_ms"] = sent.first.map(ms)
        values["first_out_processed_ms"] = processed.map(ms)
        values["first_in_ms"] = received.first.map(ms)
        values["last_out_ms"] = sent.last.map(ms)
        values["session_start_ms"] = finish.map(ms)
        return values
    }
}

/// The Network callback can win the race with the caller starting to wait.
/// Buffer one outcome. Cancellation, timeout and terminal errors wake the wait.
final class DatagramReadiness: Sendable {
    private let event = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))

    func finish(ready: Bool) {
        event.continuation.yield(ready)
        event.continuation.finish()
    }

    func wait(timeout: Duration = .seconds(15)) async throws {
        try Task.checkCancellation()
        let timer = Task { [event] in
            do { try await Task.sleep(for: timeout) } catch { return }
            event.continuation.finish()
        }
        defer { timer.cancel() }
        for await ready in event.stream {
            try Task.checkCancellation()
            guard ready else { throw LinkError.transport }
            return
        }
        try Task.checkCancellation()
        throw LinkError.timeout
    }
}

/// Only timing, allowlisted path categories and numeric system errors.
/// No addresses, SSIDs, interface names or account information.
struct UDPStartupTrace: Sendable {
    struct Sample: Sendable {
        let event: String
        let instant: ContinuousClock.Instant
        let status: String
        let reason: String
        let interface: String
        let error: Int?
    }
    private var samples: [Sample] = []
    private var started: ContinuousClock.Instant?
    private var waiting: ContinuousClock.Instant?
    private var firstWait: ContinuousClock.Instant?
    private var lastExit: ContinuousClock.Instant?
    private var finished: ContinuousClock.Instant?
    private var reachedReady = false
    private var total = Duration.zero
    private var waits = 0
    private var omitted = 0

    mutating func record(_ event: String, at now: ContinuousClock.Instant = .now,
                         status: String = "unknown", reason: String = "none",
                         interface: String = "unknown", posix: Int? = nil) {
        guard finished == nil else { return }
        if event == "start" { started = now }
        if event == "waiting", waiting == nil {
            waiting = now
            if firstWait == nil { firstWait = now }
            waits += 1
        }
        let terminal = event == "ready" || event == "failed" || event == "cancelled"
        if let began = waiting, terminal || event == "preparing" {
            total += began.duration(to: now)
            lastExit = now
            waiting = nil
        }
        if terminal { finished = now; reachedReady = event == "ready" }
        // Always retain the terminal event even on a flapping path.
        guard samples.count < 23 || terminal else { omitted += 1; return }
        samples.append(Sample(event: event, instant: now, status: status,
                              reason: reason, interface: interface, error: posix))
    }

    func report(at now: ContinuousClock.Instant = .now) -> [String: Any] {
        guard let origin = started ?? samples.first?.instant else { return [:] }
        func ms(_ duration: Duration) -> Int {
            let d = duration.components
            return Int(d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000)
        }
        func offset(_ t: ContinuousClock.Instant) -> Int { ms(origin.duration(to: t)) }
        let events = samples.map { event -> [String: Any] in
            var values: [String: Any] = ["event": event.event, "at_ms": offset(event.instant),
                                         "status": event.status, "reason": event.reason, "interface": event.interface]
            if let code = event.error { values["posix"] = code }
            return values
        }
        var values: [String: Any] = ["events": events, "omitted": omitted, "wait_count": waits,
                                     "waiting_ms": ms(total + (waiting?.duration(to: now) ?? .zero)),
                                     "started": started != nil, "ready": reachedReady]
        if let firstWait { values["first_wait_ms"] = offset(firstWait) }
        if let lastExit { values["last_wait_exit_ms"] = offset(lastExit) }
        if let finished, reachedReady { values["ready_ms"] = offset(finished) }
        return values
    }
}

private final class DatagramWire: Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "dev.dotwatch.app.transport-probe", qos: .userInitiated)
    private let readiness = DatagramReadiness()
    private struct State: Sendable {
        var trace = UDPStartupTrace()
        var ready = false
        var failed = false
        var closed = false
        var pending = 0
        var phase = "setup"
        var errorFamily = "none"
        var errorCode = 0
        var errorOperation = "none"
        var activation = ActivationTraffic()
        var sentDatagrams = 0
        var receivedDatagrams = 0
        var interface = "unknown"
        var receiver: (@Sendable (Data) -> Void)?
    }
    private let state = Mutex(State())
    init(host: NWEndpoint.Host, port: NWEndpoint.Port) {
        let parameters = NWParameters.udp
        #if os(watchOS)
        parameters.serviceClass = .interactiveVoice
        #endif
        connection = NWConnection(host: host, port: port, using: parameters)
    }
    func waitForReady() async throws {
        try await readiness.wait()
        guard state.withLock({ $0.ready && !$0.failed && !$0.closed }) else { throw LinkError.transport }
    }
    var pending: Int { state.withLock { $0.pending } }
    var failed: Bool { state.withLock { $0.failed } }
    func beginActivation() { state.withLock { $0.activation.begin() } }
    func finishActivation(at time: ContinuousClock.Instant) { state.withLock { $0.activation.end(at: time) } }
    var diagnostics: [String: Any] { state.withLock {
        ["udp_readiness": "state_callback", "udp_startup": $0.trace.report(),
         "activation_dtls": $0.activation.report, "state": $0.phase, "error_family": $0.errorFamily, "error_code": $0.errorCode,
         "error_operation": $0.errorOperation, "pending_datagrams": $0.pending,
         "sent_datagrams": $0.sentDatagrams, "received_datagrams": $0.receivedDatagrams, "interface": $0.interface]
    } }
    func setReceiver(_ receiver: @escaping @Sendable (Data) -> Void) { state.withLock { $0.receiver = receiver } }
    /// Read only the path supplied with a socket state change.
    private func trace(_ event: String, path: NWPath?, error: NWError? = nil) {
        let now = ContinuousClock.now
        var status = "unknown", reason = "none"
        if let path {
            switch path.status {
            case .satisfied: status = "satisfied"
            case .requiresConnection: status = "requires_connection"
            case .unsatisfied:
                status = "unsatisfied"
                switch path.unsatisfiedReason {
                case .notAvailable: reason = "not_available"
                case .cellularDenied: reason = "cellular_denied"
                case .wifiDenied: reason = "wifi_denied"
                case .localNetworkDenied: reason = "local_network_denied"
                case .vpnInactive: reason = "vpn_inactive"
                @unknown default: reason = "unknown"
                }
            @unknown default: break
            }
        }
        let code: Int?
        if case .posix(let value) = error { code = Int(value.rawValue) } else { code = nil }
        state.withLock {
            $0.trace.record(event, at: now, status: status, reason: reason,
                            interface: Self.interfaceLabel(path), posix: code)
        }
    }
    func start() -> ContinuousClock.Instant {
        connection.stateUpdateHandler = { [weak self] value in
            switch value {
            case .preparing: self?.trace("preparing", path: self?.connection.currentPath)
            case .ready:
                self?.trace("ready", path: self?.connection.currentPath)
                let interface = self.map { Self.interfaceLabel($0.connection.currentPath) } ?? "unknown"
                self?.state.withLock { $0.ready = true; $0.phase = "ready"; $0.interface = interface }
                self?.readiness.finish(ready: true)
            case .failed(let error):
                self?.trace("failed", path: self?.connection.currentPath, error: error)
                self?.recordError(error, operation: "state")
            case .waiting(let error):
                self?.trace("waiting", path: self?.connection.currentPath, error: error)
                self?.recordError(error, operation: "waiting", terminal: false)
            case .cancelled:
                self?.trace("cancelled", path: nil)
                self?.state.withLock { $0.failed = true; $0.phase = "cancelled" }
                self?.readiness.finish(ready: false)
            default: break
            }
        }
        let instant = ContinuousClock.now
        state.withLock { $0.trace.record("start", at: instant) }
        connection.start(queue: queue)
        receive()
        return instant
    }
    func send(_ bytes: consuming [UInt8]) -> Result<Void, WebRTCDatagramSendFailure> {
        guard bytes.count <= 2048 else { return .failure(.datagramTooLarge(actualByteCount: bytes.count, maximumByteCount: 2048)) }
        let admission = state.withLock { value -> Result<Void, WebRTCDatagramSendFailure> in
            guard !value.closed, !value.failed else { return .failure(.closed) }
            guard value.pending < 64 else { return .failure(.backpressured) }
            value.pending += 1
            return .success(())
        }
        guard case .success = admission else { return admission }
        let track = bytes.first == 23 && state.withLock { $0.activation.record(23, outgoing: true) }
        connection.send(content: Data(bytes), completion: .contentProcessed { [weak self] error in
            self?.state.withLock {
                $0.pending -= 1
                if error == nil {
                    $0.sentDatagrams += 1
                    if track { $0.activation.didProcess() }
                }
            }
            if let error { self?.recordError(error, operation: "send") }
        })
        return .success(())
    }
    private func receive() {
        guard !state.withLock({ $0.closed }) else { return }
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let error { self.recordError(error, operation: "receive"); return }
            if let data, data.count <= 2048 {
                let receiver = self.state.withLock { value -> (@Sendable (Data) -> Void)? in
                    value.receivedDatagrams += 1
                    if data.first == 23 { value.activation.record(23, outgoing: false) }
                    return value.closed ? nil : value.receiver
                }
                receiver?(data)
            }
            self.receive()
        }
    }
    /// Tipo de red por la que sale el UDP, sin direcciones.
    private static func interfaceLabel(_ path: NWPath?) -> String {
        guard let path else { return "unknown" }
        if path.usesInterfaceType(.wifi) { return "wifi" }
        if path.usesInterfaceType(.cellular) { return "cellular" }
        if path.usesInterfaceType(.wiredEthernet) { return "wired" }
        if path.usesInterfaceType(.loopback) { return "loopback" }
        if path.usesInterfaceType(.other) { return "other" }
        return "none"
    }
    func close() {
        state.withLock { $0.closed = true; $0.receiver = nil }
        readiness.finish(ready: false)
        connection.cancel()
    }
    private func recordError(_ error: NWError, operation: String, terminal: Bool = true) {
        state.withLock {
            guard !$0.closed else { return }
            $0.failed = $0.failed || terminal
            $0.phase = terminal ? "failed" : "waiting"
            guard $0.errorOperation == "none" else { return }
            $0.errorOperation = operation
            switch error {
            case .posix(let code): $0.errorFamily = "posix"; $0.errorCode = Int(code.rawValue)
            case .dns(let code): $0.errorFamily = "dns"; $0.errorCode = Int(code)
            case .tls(let code): $0.errorFamily = "tls"; $0.errorCode = Int(code)
            default: $0.errorFamily = "other"
            }
        }
        if terminal { readiness.finish(ready: false) }
    }
}
