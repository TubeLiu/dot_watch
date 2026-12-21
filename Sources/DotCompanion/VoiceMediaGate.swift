/// One peer, one signaling path. Neither RTP nor a transport notification is
/// permission to send audio. Only fixed labels can enter the diagnostic log.
public struct VoiceMediaGate: Sendable {
    public enum Step: Sendable { case transport, attached }
    public enum LiveEvent: String, Sendable {
        case warmed = "session.warmed", started = "session.started", closed = "session.closed"
        case attached = "application.bem.attached"
        case invalidSession = "edge_invalid_session", changed = "edge_preparation_changed"
        case rejected = "edge_bootstrap_rejected", mismatch = "edge_session_mismatch"
        case missingID = "edge_session_id_missing", other = "other"
    }

    public private(set) var canReceive = false
    private let live: Bool
    private var callID: String?
    private var warmed = false
    private var authorized = false
    private var closed = false
    public var canSend: Bool { canReceive && authorized && (!live || warmed) && !closed }

    // This never authorizes a capture buffer. Only a fixed, synthetic Opus
    // silence packet may be sent on a warmed peer while waiting for start.
    public var canSendStartupSilence: Bool {
        live && canReceive && callID != nil && warmed && !authorized && !closed
    }

    public enum SilenceStep: Sendable { case skip, observe, send }
    public func startupSilenceStep(enabled: Bool, dialed: Bool, sent: Int, failed: Bool) -> SilenceStep {
        guard dialed, canSendStartupSilence, sent < 500, !failed else { return .skip }
        return enabled ? .send : .observe
    }

    public init(live: Bool = false) { self.live = live }

    public mutating func complete(_ step: Step) {
        guard !closed else { return }
        switch step {
        case .transport: canReceive = true
        case .attached: if !live { authorized = true }
        }
    }

    /// Called only after submitting bootstrap on this peer. A warm notification
    /// can already be buffered while the local channel-open callback runs.
    public mutating func submittedBootstrap(for id: String) {
        guard live, canReceive, !closed, callID == nil else { return }
        callID = id
    }

    /// Match both web-client signals to the HTTP call, in either order. The
    /// thread attachment is useful for timing but cannot release the microphone.
    public mutating func receive(_ value: [String: Any]) -> LiveEvent {
        guard let callID, !closed else { return .other }
        let signal: LiveEvent
        let id: String?
        switch value["type"] as? String {
        case "session.warmed":
            signal = .warmed
            id = value["session_id"] as? String
        case "session.started":
            signal = .started
            id = (value["session"] as? [String: Any])?["id"] as? String
        case "session.closed":
            close()
            return .closed
        case "application.event":
            guard let event = value["event"] as? [String: Any] else { return .other }
            id = event["session_id"] as? String
            switch event["type"] as? String {
            case "application.bem.attached": signal = .attached
            case "error":
                switch (event["error"] as? [String: Any])?["code"] as? String {
                case "invalid_session": signal = .invalidSession
                case "call_preparation_changed": signal = .changed
                default: signal = .rejected
                }
                close()
                return id == nil || id == callID ? signal : .mismatch
            default: return .other
            }
        default: return .other
        }
        guard let id else { return .missingID }
        guard id == callID else { close(); return .mismatch }
        if signal == .warmed { warmed = true }
        if signal == .started { authorized = true }
        return signal
    }

    public static func audioMilestone(for type: String) -> String? {
        switch type {
        case "output_audio_buffer.started", "response.audio.delta", "response.output_audio.delta",
             "response.audio.started", "response.output_audio.started": return "first_output_audio_event"
        case "response.output_item.added", "response.content_part.added", "turn.delta": return "first_output_item_event"
        case "input_audio_buffer.speech_started": return "first_input_activity_event"
        case "response.done", "turn.done": return "first_response_done_event"
        default: return nil
        }
    }

    public mutating func close() { closed = true; canReceive = false; callID = nil }
}
