import Foundation

public struct DotVoiceConnection: Sendable, Equatable {
    public let callID: String
    public let dotID: String
    public let answerSDP: String

    public var isLive: Bool { callID.hasPrefix("live_") }
    fileprivate static func validCallID(_ id: String) -> Bool {
        id.range(of: #"^(?:rtc|live)_[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil
    }

    fileprivate init(dotID: String, liveID: String, answer: String) {
        self.dotID = dotID
        self.callID = liveID
        self.answerSDP = answer
    }

    init(dotID: String, location: String?, answer: Data) throws {
        guard let location, let url = URL(string: location),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let callID = components.path.split(separator: "/").last.map(String.init),
              callID.hasPrefix("rtc_"), Self.validCallID(callID),
              let sdp = String(data: answer, encoding: .utf8), sdp.hasPrefix("v=0"),
              sdp.utf8.count <= 1024 * 1024 else { throw DotError.invalidResponse }
        self.dotID = dotID
        self.callID = callID
        self.answerSDP = sdp
    }
}

/// Only changes STOP. Other clients keep their existing request behavior.
public struct DotStopPolicy: Sendable {
    let deadline: Duration?
    let isolated: Bool
    let retryDeadline: Duration?
    let retryIsolated: Bool
    let retryDelay: Duration

    /// Reuse the Watch HTTP pool first. Only the bounded fallback is isolated.
    public static let watchDefault = watchExtended
    public static let watchExtended = DotStopPolicy(deadline: .seconds(15), isolated: false,
                                                   retryDeadline: .seconds(5), retryIsolated: true,
                                                   retryDelay: .milliseconds(500))
    public static let watchIsolated = DotStopPolicy(deadline: .seconds(5), isolated: true,
                                                   retryDeadline: .seconds(5), retryIsolated: true,
                                                   retryDelay: .milliseconds(500))
}

/// The observed Dot-specific API. The service chooses context, model, voice and capabilities.
/// WebRTC supplies the SDP; nothing here starts a generic assistant or changes Dot's instructions.
public actor DotVoiceAPI {
    private let http: DotHTTPClient
    private let stopPolicy: DotStopPolicy
    private var connection: DotVoiceConnection?
    private var operationInFlight = false
    private var attached = false
    private var ticket: LiveTicket?
    private var refreshed = false
    private var renewedWhileWaiting = false
    public enum StopOutcome: String, Sendable { case acknowledged, routeMissing = "route_missing" }
    public private(set) var stopOutcome: StopOutcome?

    // Keep the offer with its ticket. Only the original peer may use the answer.
    private struct LiveTicket {
        let id: String
        let body: JSONValue
        let expiresAt: Int
        // Pin the server lifetime when the response arrives. A clock change
        // during sleep must never extend the original reservation.
        let deadline: ContinuousClock.Instant

        func remaining(at now: ContinuousClock.Instant = .now) -> Double {
            let interval = now.duration(to: deadline).components
            return min(Double(expiresAt) - Date.now.timeIntervalSince1970,
                       Double(interval.seconds) + Double(interval.attoseconds) / 1e18)
        }
    }
    private var uncertainAllocation = false

    /// The optional shorter deadline applies only to STOP, including recovery.
    /// Allocation and attach preserve their original timeout and ownership rules.
    public init(http: DotHTTPClient, stopDeadline: Duration? = nil) {
        self.http = http
        self.stopPolicy = DotStopPolicy(deadline: stopDeadline, isolated: false,
                                        retryDeadline: stopDeadline, retryIsolated: false, retryDelay: .zero)
    }

    public init(http: DotHTTPClient, stopPolicy: DotStopPolicy) {
        self.http = http
        self.stopPolicy = stopPolicy
    }

    public enum Route: String, Sendable { case legacy, edge }

    public func create(dot: DotIdentity, offerSDP: String) async throws -> DotVoiceConnection {
        try await create(dot: dot, offerSDP: offerSDP, route: .legacy)
    }

    public func create(dot: DotIdentity, offerSDP: String, route: Route) async throws -> DotVoiceConnection {
        guard connection == nil, !operationInFlight, !uncertainAllocation else { throw DotError.callAlreadyActive }
        guard offerSDP.hasPrefix("v=0"), offerSDP.utf8.count <= 1024 * 1024 else { throw DotError.invalidResponse }
        operationInFlight = true
        defer { operationInFlight = false }
        stopOutcome = nil
        renewedWhileWaiting = false
        if route == .edge {
            var app: [String: JSONValue] = ["product": .string("dot")]
            if let voice = dot.voicePreference { app["voice"] = .string(voice) }
            let body = JSONValue.object([
                "app": .object(app),
                "app_prewarm": .object(["dot_id": .string(dot.dotID), "timezone": .string(TimeZone.current.identifier)]),
                "transport": .object(["type": .string("webrtc"), "sdp": .string(offerSDP)])
            ])
            return try await requestTicket(dotID: dot.dotID, body: body, refreshing: nil)
        }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await http.authenticatedRequest(Self.base(dot.dotID), method: "POST",
                                                                  body: .object(["sdp": .string(offerSDP)]))
        } catch {
            // A cancelled/failed HTTP response cannot prove that allocation did not occur.
            uncertainAllocation = true
            throw error
        }
        guard [200, 201].contains(response.statusCode) else {
            if response.statusCode >= 500 || response.statusCode == 408 { uncertainAllocation = true }
            throw DotError.http(response.statusCode)
        }
        let created: DotVoiceConnection
        do { created = try DotVoiceConnection(dotID: dot.dotID, location: response.value(forHTTPHeaderField: "Location"), answer: data) }
        catch { uncertainAllocation = true; throw error }
        connection = created
        attached = false
        return created
    }

    /// Only the exact current ticket may start ICE. Explicit preparation races
    /// transport with one refresh. A just-created direct ticket needs no refresh
    /// if it has enough time left for the initial connectivity checks.
    public enum Activation: Sendable { case direct, overlap, refreshFirst }

    /// Monotonic server lifetime independent of the local verification cache.
    /// An unbounded visit follows this ticket only. No implicit renewal.
    public struct WaitingTicket: Sendable {
        public let expires: ContinuousClock.Instant
        public let renewAt: ContinuousClock.Instant?
        public let remainingMS: Int
    }

    public func waitingTicket(for call: DotVoiceConnection, until limit: ContinuousClock.Instant? = nil) throws -> WaitingTicket {
        guard let ticket, connection == call, !operationInFlight, !uncertainAllocation, !refreshed else {
            throw DotError.callNotActive
        }
        let now = ContinuousClock.now
        let seconds = ticket.remaining(at: now)
        guard seconds > 0, limit.map({ $0 > now }) ?? true else { throw CancellationError() }
        let expiry = min(ticket.deadline, now.advanced(by: .seconds(seconds)))
        // One attempt only for a ticket expiring inside this visit. Never
        // contact the refresh endpoint merely because a local GET aged out.
        let renewal = !renewedWhileWaiting && expiry < (limit ?? expiry) && seconds > 1
            ? max(now, expiry - .seconds(5)) : nil
        return WaitingTicket(expires: expiry, renewAt: renewal, remainingMS: Int(seconds * 1000))
    }

    /// A pre-dial window cannot outlive the server ticket. Use a monotonic
    /// deadline for waiting, then check wall-clock expiry again at activation.
    public func dialDeadline(for call: DotVoiceConnection, verifiedUntil: ContinuousClock.Instant) throws -> ContinuousClock.Instant {
        let plan = try waitingTicket(for: call, until: verifiedUntil)
        return min(plan.expires, verifiedUntil)
    }

    public func activation(for call: DotVoiceConnection, prepared: Bool) throws -> Activation {
        guard let ticket, connection == call, !refreshed, !operationInFlight,
              !uncertainAllocation else { throw DotError.callNotActive }
        let remaining = ticket.remaining()
        guard remaining > 0 else { throw DotError.invalidResponse }
        if remaining < 5 { return .refreshFirst }
        return prepared ? .overlap : .direct
    }

    /// A 200 keeps the original peer and answer. A 201 takes the peer whose
    /// offer was submitted here. No peer can bootstrap before this settles.
    public func refresh(_ call: DotVoiceConnection, replacementOffer: String? = nil) async throws -> DotVoiceConnection {
        try await updateTicket(call, replacementOffer: replacementOffer, beforeDial: false)
    }

    /// The original peer is still unused. Resubmit its original offer and all
    /// settings. A 201 can therefore be applied to that same, still idle peer.
    public func renewWaitingTicket(_ call: DotVoiceConnection) async throws -> DotVoiceConnection {
        guard !renewedWhileWaiting, let ticket,
              ticket.remaining() <= 5.1 else { throw DotError.callNotActive }
        return try await updateTicket(call, replacementOffer: nil, beforeDial: true)
    }

    private func updateTicket(_ call: DotVoiceConnection, replacementOffer: String?, beforeDial: Bool) async throws -> DotVoiceConnection {
        guard connection == call, let ticket, !operationInFlight, !uncertainAllocation,
              !refreshed else { throw DotError.callNotActive }
        guard ticket.remaining() > 0,
              var fields = ticket.body.object else { throw DotError.invalidResponse }
        if let replacementOffer {
            guard replacementOffer.hasPrefix("v=0"), replacementOffer.utf8.count <= 1024 * 1024,
                  replacementOffer != ticket.body["transport"]["sdp"].string else { throw DotError.invalidResponse }
            fields["transport"] = .object(["type": .string("webrtc"), "sdp": .string(replacementOffer)])
        }
        operationInFlight = true
        self.ticket = nil
        defer { operationInFlight = false }
        let result = try await requestTicket(dotID: call.dotID, body: .object(fields), refreshing: ticket)
        if beforeDial { renewedWhileWaiting = true } else { refreshed = true }
        return result
    }

    public func usable(_ call: DotVoiceConnection) -> Bool {
        guard let ticket, connection == call, refreshed, !operationInFlight, !uncertainAllocation else { return false }
        return ticket.remaining() > 0
    }

    /// Consume the ticket once, before allowing any application data to leave.
    /// The Dot web client sends these settings on the selected peer's open
    /// oai-events channel. No SDP, credentials or unsolicited call reason.
    public func takeBootstrap(for call: DotVoiceConnection, direct: Bool = false) throws -> Data {
        if direct {
            guard try activation(for: call, prepared: false) == .direct else { throw DotError.callNotActive }
        } else {
            guard usable(call) else { throw DotError.callNotActive }
        }
        guard let ticket else { throw DotError.callNotActive }
        let frame = try JSONValue.object([
            "type": .string("application.event"),
            "event": .object([
                "type": .string("application.call.bootstrap"),
                "app": ticket.body["app"],
                "app_prewarm": ticket.body["app_prewarm"]
            ])
        ]).encoded()
        self.ticket = nil // Keep the call and its STOP ownership until release.
        return frame
    }

    private func requestTicket(dotID: String, body: JSONValue, refreshing old: LiveTicket?) async throws -> DotVoiceConnection {
        let id = old?.id
        let root = EndpointPolicy.connections
        let url = id.map { root.appendingPathComponent($0) } ?? root
        let data: Data, response: HTTPURLResponse
        do { (data, response) = try await http.authenticatedRequest(url, method: "POST", body: body) }
        catch { uncertainAllocation = true; throw error }
        let status = response.statusCode
        guard status == 201 || (id != nil && status == 200) else {
            if status >= 500 || status == 408 || (200...299).contains(status) { uncertainAllocation = true }
            throw DotError.http(status)
        }
        guard let result = try? JSONValue.decode(data), let liveID = result["call_id"].string,
              liveID.hasPrefix("live_"), DotVoiceConnection.validCallID(liveID) else {
            uncertainAllocation = true
            throw DotError.invalidResponse
        }
        let answer = result["transport"]["sdp"].string ?? ""
        if status == 201 {
            let previousID = connection?.callID
            // Preserve a known STOP target even if later answer validation fails.
            connection = DotVoiceConnection(dotID: dotID, liveID: liveID, answer: answer)
            ticket = nil
            if let id, id == result["id"].string || previousID == liveID { throw DotError.invalidResponse }
        } else if liveID != connection?.callID || id != result["id"].string {
            uncertainAllocation = true
            throw DotError.invalidResponse
        }
        guard let connection, let connectionID = result["id"].string, DotIdentity.safeIdentifier(connectionID),
              let expiresAt = result["expires_at"].int, Double(expiresAt) > Date.now.timeIntervalSince1970,
              result["transport"]["type"].string == "webrtc", answer.hasPrefix("v=0"),
              answer.utf8.count < 128 * 1024, answer.components(separatedBy: .newlines).contains(where: { $0.hasPrefix("m=audio ") })
        else { throw DotError.invalidResponse }
        let selectedBody: JSONValue
        if status == 200 {
            guard let old, answer == connection.answerSDP else { throw DotError.invalidResponse }
            selectedBody = old.body
        } else { selectedBody = body }
        let now = ContinuousClock.now
        let lifetime = Double(expiresAt) - Date.now.timeIntervalSince1970
        guard lifetime > 0, lifetime < Double(Int.max / 1000) else { throw DotError.invalidResponse }
        ticket = LiveTicket(id: connectionID, body: selectedBody, expiresAt: expiresAt,
                            deadline: now + .seconds(lifetime))
        return connection
    }

    /// Apply the returned SDP locally first, then attach. Keep input muted until both complete.
    public func attach(_ call: DotVoiceConnection) async throws {
        guard connection == call, !operationInFlight else { throw DotError.callNotActive }
        guard !call.isLive else { throw DotError.callNotActive }
        if attached { return }
        operationInFlight = true
        defer { operationInFlight = false }
        let (_, response) = try await http.authenticatedRequest(Self.actionURL(call, "attach"), method: "POST")
        guard [200, 204].contains(response.statusCode) else { throw DotError.http(response.statusCode) }
        attached = true
    }

    /// Gate capture and further media delivery before calling. A failed stop retains ownership for retry.
    public func stop(_ call: DotVoiceConnection) async throws {
        try await stop(call, retryOnTimeout: false)
    }

    public func stop(_ call: DotVoiceConnection, retryOnTimeout: Bool, durationMS: Int? = nil) async throws {
        guard connection == call, !operationInFlight else { throw DotError.callNotActive }
        operationInFlight = true
        defer { operationInFlight = false }
        stopOutcome = try await sendStop(Self.actionURL(call, "stop"), retryOnTimeout: retryOnTimeout,
                                         live: call.isLive, durationMS: durationMS)
        ticket = nil
        refreshed = false
        connection = nil
        attached = false
    }

    public var ownedConnection: DotVoiceConnection? { connection }
    public var allocationNeedsReconciliation: Bool { uncertainAllocation }

    /// Recover only a persisted stop target after process termination. No SDP is
    /// restored and this cannot open a microphone or create/attach a connection.
    public func stopRecovered(dotID: String, callID: String, retryOnTimeout: Bool = false) async throws {
        guard connection == nil, !operationInFlight, !uncertainAllocation,
              DotIdentity.safeIdentifier(dotID), DotVoiceConnection.validCallID(callID) else { throw DotError.invalidResponse }
        operationInFlight = true
        defer { operationInFlight = false }
        let url = Self.base(dotID).appendingPathComponent(callID).appendingPathComponent("stop")
        stopOutcome = try await sendStop(url, retryOnTimeout: retryOnTimeout, live: callID.hasPrefix("live_"), durationMS: nil)
    }

    // Only a validated STOP target is safe to repeat. Keep operationInFlight
    // and ownership throughout both requests, including a lost first reply.
    private func sendStop(_ url: URL, retryOnTimeout: Bool, live: Bool, durationMS: Int?) async throws -> StopOutcome {
        let body: JSONValue? = live ? .object(["client_duration_ms": .number(Double(max(0, durationMS ?? 0)))]) : nil
        for attempt in 0...1 {
            do {
                let (data, response) = try await http.authenticatedRequest(
                    url, method: "POST", body: body, deadline: attempt == 0 ? stopPolicy.deadline : stopPolicy.retryDeadline,
                    automaticRetry: attempt == 1, isolatedStop: attempt == 0 ? stopPolicy.isolated : stopPolicy.retryIsolated)
                let status = response.statusCode
                if live {
                    // An absent route is terminal for this target, but does
                    // not prove the server finished processing the call.
                    if status == 404, (try? JSONValue.decode(data)["detail"].string) == "Voice call not found or routing expired" {
                        return .routeMissing
                    }
                    guard status == 200 || status == 204 else { throw DotError.http(status) }
                } else if !Self.stopped(status) { throw DotError.http(status) }
                return .acknowledged
            } catch let error as URLError where retryOnTimeout && attempt == 0 {
                let staleConnection = !stopPolicy.isolated && stopPolicy.retryIsolated &&
                    (error.code == .networkConnectionLost || error.code == .cannotConnectToHost)
                guard error.code == .timedOut || staleConnection else { throw error }
                try Task.checkCancellation()
                if stopPolicy.retryDelay > .zero { try await Task.sleep(for: stopPolicy.retryDelay) }
                try Task.checkCancellation()
            }
        }
        throw URLError(.timedOut)
    }

    /// 404 y 410: el servidor ya no tiene la llamada. 409: ya registró un «stop»
    /// para esta llamada (responde que la clave de idempotencia ya se usó), lo que
    /// pasa si la primera respuesta se perdió. Las tres cuentan como colgada.
    private static func stopped(_ status: Int) -> Bool { [200, 204, 404, 409, 410].contains(status) }

    private static func base(_ dotID: String) -> URL {
        EndpointPolicy.api.appendingPathComponent("tbo").appendingPathComponent(dotID).appendingPathComponent("voice/calls")
    }

    private static func actionURL(_ call: DotVoiceConnection, _ action: String) -> URL {
        // Location is never followed; only a validated identifier is used with the fixed origin.
        base(call.dotID).appendingPathComponent(call.callID).appendingPathComponent(action)
    }
}
