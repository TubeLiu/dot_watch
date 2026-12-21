/// One monotonic clock per dial. Every milestone keeps its first occurrence.
/// In particular, retries cannot move the hangup or local audio timestamps.
public struct VoiceCallTiming: Sendable {
    private let start: ContinuousClock.Instant
    public private(set) var milestones: [String: Int]
    public private(set) var holds: [[String: Int]] = []

    public init(start: ContinuousClock.Instant = .now, preparing: Bool = false) {
        self.start = start
        milestones = [preparing ? "tap_prepare" : "tap_call": 0]
    }

    public mutating func mark(_ step: String, at instant: ContinuousClock.Instant = .now) {
        guard milestones[step] == nil, instant >= start else { return }
        let time = start.duration(to: instant).components
        milestones[step] = Int(time.seconds * 1_000 + time.attoseconds / 1_000_000_000_000_000)
    }

    /// Keep the individual intervals as the first resume can precede dimming.
    public mutating func recordHold(from begin: ContinuousClock.Instant, to end: ContinuousClock.Instant) {
        guard begin >= start, end >= begin else { return }
        func offset(_ instant: ContinuousClock.Instant) -> Int {
            let d = start.duration(to: instant).components
            return Int(d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000)
        }
        if holds.count == 8 { holds.removeFirst() }
        holds.append(["start": offset(begin), "resume": offset(end)])
        mark("preparation_resumed", at: end)
    }

    /// Actual intersection only. Neither an early start nor HTTP refresh
    /// alone implies the call finished any sooner.
    public var dialOverlapTimings: [String: Int] {
        var values = [String: Int]()
        values["tap_to_performed"] = elapsed("callkit_performed", from: "tap_call")
        values["tap_to_transport_start"] = elapsed("edge_activate_start", from: "tap_call")
        values["transport_to_bootstrap"] = elapsed("edge_bootstrap_sent", from: "transport_ready")
        values["audio_to_bootstrap"] = elapsed("edge_bootstrap_sent", from: "audio_ready_muted")
        if let tap = milestones["tap_call"], let check = milestones["dial_identity_start"],
           let checked = milestones["dial_identity_done"] {
            values["identity_after_tap"] = max(0, checked - max(tap, check))
            if let start = milestones["edge_activate_start"], let ready = milestones["transport_ready"],
               milestones["edge_ticket_replaced"] == nil {
                values["identity_and_transport"] = max(0, min(checked, ready) - max(tap, check, start))
            }
        }
        if let audioStart = milestones["callkit_start"], let audioEnd = milestones["audio_ready_muted"],
           let networkStart = milestones["edge_activate_start"], let networkEnd = milestones["transport_ready"] {
            values["audio_and_transport"] = max(0, min(audioEnd, networkEnd) - max(audioStart, networkStart))
        }
        return values
    }

    /// Socket events are relative to socket start. Compare both arms on
    /// the same tap clock, independent of when the offer was generated.
    public func udpTimings(_ trace: [String: Any]) -> [String: Int] {
        guard let tap = milestones["tap_call"], let socket = milestones["udp_socket_start"],
              milestones["edge_ticket_replaced"] == nil else { return [:] }
        var result = ["tap_to_socket": socket - tap]
        if let performed = milestones["callkit_performed"] { result["performed_to_socket"] = socket - performed }
        if let activated = milestones["callkit_did_activate"] {
            result["tap_to_activation"] = activated - tap
            result["socket_minus_activation"] = socket - activated
            if let first = trace["first_wait_ms"] as? Int {
                result["first_wait_minus_activation"] = socket + first - activated
            }
            if let last = trace["last_wait_exit_ms"] as? Int {
                result["last_wait_exit_minus_activation"] = socket + last - activated
            }
        }
        if let ready = trace["ready_ms"] as? Int {
            result["tap_to_udp_ready"] = socket + ready - tap
            if let activated = milestones["callkit_did_activate"] {
                result["udp_ready_minus_activation"] = socket + ready - activated
            }
            if let waiting = trace["waiting_ms"] as? Int {
                result["udp_waiting"] = waiting
                result["udp_outside_waiting"] = max(0, ready - waiting)
            }
        }
        return result
    }

    /// The HTTP request, CallKit and local audio closure run concurrently.
    /// Only an acknowledged STOP supplies a server confirmation time.
    public var hangupTimings: [String: Int] {
        var values = [String: Int]()
        for key in ["capture_closed", "local_io_silenced", "local_audio_closed", "server_stop_start", "server_stop_confirmed",
                    "system_end_start", "engine_stop_start", "engine_stopped",
                    "system_end_confirmed", "transport_end_done", "end_confirmed"] {
            values[key] = elapsed(key, from: "tap_end")
        }
        values["waiting_after_audio"] = elapsed("server_stop_confirmed", from: "local_audio_closed")
        return values
    }

    /// An allocation in progress may replace the STOP target. Only race
    /// teardown for a committed reservation that was never consumed.
    public func canReleaseIdleTicket(allocating: Bool) -> Bool {
        !allocating && milestones["tap_prepare"] != nil && milestones["tap_call"] == nil &&
            milestones["edge_prepared"] != nil && milestones["edge_bootstrap_sent"] == nil &&
            (milestones["waiting_refresh_start"] == nil || milestones["waiting_refresh_done"] != nil)
    }

    /// The toggle describes intent. Only successful sends are evidence of
    /// exposure. A call with no warm-to-start gap is not an off control.
    public func silenceTrial(live: Bool, enabled: Bool, sent: Int) -> String {
        guard milestones["tap_call"] != nil else { return "not_dialed" }
        guard live else { return "legacy" }
        guard milestones["edge_bootstrap_sent"] != nil else { return "no_bootstrap" }
        if milestones["startup_silence_failed"] != nil { return "send_failed" }
        guard milestones["voice_ready"] != nil else { return "not_connected" }
        guard milestones["startup_silence_opportunity"] != nil else { return "no_window" }
        if !enabled { return sent == 0 ? "disabled" : "unexpected_send" }
        return sent > 0 ? "sent" : "not_sent"
    }

    public var openingTimings: [String: Int] {
        var values = [String: Int]()
        values["dial_to_ready"] = elapsed("voice_ready", from: "tap_call")
        values["dial_to_played"] = elapsed("first_playback_signal_completed", from: "tap_call")
        values["ready_to_played"] = elapsed("first_playback_signal_completed", from: "voice_ready")
        values["ready_to_signal"] = elapsed("first_signal_packet_received", from: "voice_ready")
        values["signal_to_played"] = elapsed("first_playback_signal_completed", from: "first_signal_packet_received")
        values["bootstrap_to_first_silence"] = elapsed("first_startup_silence_sent", from: "edge_bootstrap_sent")
        values["prepared_to_dial"] = elapsed("tap_call", from: "edge_prepared")
        return values
    }

    /// Only a measured overlap. A session notification is not attach consent.
    public var readinessWindow: [String: Int] {
        guard let started = milestones["session_started_received"],
              let transport = milestones["transport_ready"], let attached = milestones["attach_done"],
              milestones["voice_ready"] != nil else { return [:] }
        return ["session_before_attach_ms": max(0, attached - started),
                "both_before_attach_ms": max(0, attached - max(started, transport))]
    }

    /// The age of the selected ticket separates time spent preparing before
    /// bootstrap from time spent awaiting the matching remote start event.
    public var activationWindow: [String: Int] {
        guard milestones["edge_bootstrap_sent"] != nil else { return [:] }
        let original = milestones["waiting_replaced"] == nil ? "allocate_done" : "waiting_refresh_done"
        let ticket = milestones["edge_ticket_replaced"] == nil ? original : "edge_refresh_done"
        var values = [String: Int]()
        values["ticket_to_bootstrap"] = elapsed("edge_bootstrap_sent", from: ticket)
        values["ticket_to_started"] = elapsed("session_started_received", from: ticket)
        values["bootstrap_to_started"] = elapsed("session_started_received", from: "edge_bootstrap_sent")
        values["started_to_handled"] = elapsed("session_started_handled", from: "session_started_received")
        values["handled_to_voice_ready"] = elapsed("voice_ready", from: "session_started_handled")
        return values
    }

    public func elapsed(_ end: String, from begin: String) -> Int? {
        guard let finish = milestones[end], let initial = milestones[begin], finish >= initial else { return nil }
        return finish - initial
    }
}
