/// One foreground read, scoped to the exact account, credential and grant.
/// Once claimed by a dial, cancellation belongs to that dial, not the view.
@MainActor public final class VoicePreflight<Key: Equatable & Sendable, Value: Sendable> {
    public typealias Lookup = @Sendable () async throws -> Value
    public struct Ticket: Sendable {
        fileprivate let task: Task<(Value, ContinuousClock.Instant), Error>
        fileprivate let expires: ContinuousClock.Instant
        public var expired: Bool { ContinuousClock.now >= expires }
        public func cancel() { task.cancel() }
    }
    private var pending: (key: Key, ticket: Ticket)?
    private var expiration: Task<Void, Never>?
    private let lifetime: Duration

    public init(lifetime: Duration = .seconds(15)) { self.lifetime = lifetime }

    public func prepare(key: Key, lookup: @escaping Lookup) {
        let now = ContinuousClock.now
        if let pending, pending.key == key, now < pending.ticket.expires { return }
        invalidate()
        let expires = now.advanced(by: lifetime)
        // Begin the GET without waiting for the first SwiftUI render to finish.
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let value = try await lookup()
            try Task.checkCancellation()
            return (value, ContinuousClock.now)
        }
        pending = (key, Ticket(task: task, expires: expires))
        status = "scheduled"
        expiration = Task { [weak self] in
            do { try await Task.sleep(until: expires, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            self?.invalidate()
            self?.status = "expired"
        }
    }

    public func invalidate() {
        expiration?.cancel(); expiration = nil
        if pending != nil { status = "invalidated" }
        pending?.ticket.task.cancel(); pending = nil
    }

    /// Preserve the reason a foreground check was not consumed even after
    /// the expiry task has discarded its result. Never retain account data.
    public private(set) var status = "not_started"

    public func take(key: Key, at now: ContinuousClock.Instant = .now) -> Ticket? {
        guard let entry = pending else { return nil }
        guard entry.key == key, now < entry.ticket.expires else {
            invalidate(); status = entry.key == key ? "expired" : "changed"; return nil
        }
        status = "claimed"
        pending = nil
        expiration?.cancel(); expiration = nil
        return entry.ticket
    }

    public nonisolated static func resolve(_ ticket: Ticket?, tappedAt: ContinuousClock.Instant,
                                           retryIf: @Sendable (Error) -> Bool = { _ in true },
                                           lookup: Lookup) async throws -> (value: Value, source: String) {
        // take() transfers ownership to the dial, including its expiry timer.
        // Never join an expired speculative read until the HTTP timeout.
        if let ticket, !ticket.expired {
            let expiry = Task {
                do { try await Task.sleep(until: ticket.expires, clock: .continuous) } catch { return }
                ticket.cancel()
            }
            defer { expiry.cancel() }
            let result = await withTaskCancellationHandler {
                await ticket.task.result
            } onCancel: { ticket.task.cancel() }
            try Task.checkCancellation()
            if case let .failure(error) = result, !ticket.expired, !retryIf(error) { throw error }
            if case let .success((value, completed)) = result, !ticket.expired {
                return (value, completed <= tappedAt ? "prefetched" : "joined")
            }
        }
        try Task.checkCancellation()
        ticket?.cancel()
        let value = try await lookup()
        try Task.checkCancellation()
        return (value, ticket == nil ? "live" : "fallback")
    }
}

/// A short-lived routing hint for read-only verification, never a verified
/// credential. It is deliberately not Codable and never written to disk.
public struct VoiceThreadHint<Key: Equatable & Sendable, Target: Sendable>: Sendable {
    private let key: Key
    private let target: Target
    private let expires: ContinuousClock.Instant

    public init(key: Key, target: Target, at now: ContinuousClock.Instant = .now) {
        self.key = key; self.target = target; expires = now.advanced(by: .seconds(300))
    }

    public enum Status: String, Sendable { case available, expired, changed }
    public func status(for key: Key, at now: ContinuousClock.Instant = .now) -> Status {
        guard key == self.key else { return .changed }
        return now < expires ? .available : .expired
    }

    public func value(for key: Key, at now: ContinuousClock.Instant = .now) -> Target? {
        status(for: key, at: now) == .available ? target : nil
    }
}

/// One optional allocation per visit, plus one after a confirmed, connected
/// call. Repeated scene changes and releasing unused tickets cannot rearm it.
public struct VoiceAutoPreparation: Sendable {
    private var consumed = false
    public private(set) var afterCall = false
    public init() {}
    public mutating func update(enabled: Bool, foreground: Bool, eligible: Bool, busy: Bool) -> Bool {
        if !enabled { self = Self(); return false }
        if !foreground {
            if !busy { self = Self() }
            return false
        }
        guard eligible, !busy, !consumed else { return false }
        consumed = true
        return true
    }
    public mutating func didStart() { consumed = true; afterCall = false }

    /// Called only once cleanup has released local audio and CallKit.
    public mutating func didFinish(connected: Bool, acknowledged: Bool, userEnded: Bool) {
        guard connected, acknowledged, userEnded else { return }
        consumed = false
        afterCall = true
    }
}

/// Created for a single confirmed dial. CallKit may perform the outgoing
/// action before audio activation. This signal allows transport setup only.
@MainActor public final class VoiceTransportStart {
    public enum Source: String, Sendable {
        case callPerformed = "call_performed"
        case audioReady = "audio_ready"
    }
    /// Preparing the peer is allowed earlier than starting its UDP socket.
    /// Activation can arrive before or after the peer has been prepared.
    public static func canStartUDP(performed: Bool, audioActive: Bool, stopped: Bool) -> Bool {
        performed && audioActive && !stopped
    }

    private let signal = AsyncStream<Source>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private var cancelled = false
    private var claimed = false
    public init() {}

    public func allow(_ source: Source) {
        guard !cancelled else { return }
        signal.continuation.yield(source)
        signal.continuation.finish()
    }

    public func cancel() {
        cancelled = true
        signal.continuation.finish()
    }

    public func wait() async throws -> Source {
        guard !claimed, !cancelled else { throw CancellationError() }
        claimed = true
        for await source in signal.stream {
            try Task.checkCancellation()
            guard !cancelled else { throw CancellationError() }
            return source
        }
        throw CancellationError()
    }
}

/// Wait on the server's monotonic deadline. A maintenance wake-up can never
/// fabricate a tap. Keep a tap buffered during an in-flight ticket request.
@MainActor public final class VoiceDialWindow {
    public enum Action: Equatable, Sendable { case dial(ContinuousClock.Instant), renew, recheck, resumeRecheck, expiryRecheck }
    public enum Visibility: Sendable { case active, dimmed, inactive, background }
    public private(set) var visibility: Visibility = .active
    public private(set) var inactiveUntil: ContinuousClock.Instant?
    public private(set) var serverDeadline: ContinuousClock.Instant?
    public private(set) var wakeCount = 0
    private var visibilityWaiter: AsyncStream<Void>.Continuation?

    /// A response can arrive after the display sleeps. Retire the short
    /// pre-allocation grace and never move the same ticket's expiry later.
    public func holdTicket(until expiry: ContinuousClock.Instant) {
        let bound = min(serverDeadline ?? expiry, expiry)
        serverDeadline = bound
        deadline = min(maximum ?? bound, bound)
        inactiveUntil = nil
    }

    /// Allow the four-second read to finish before a typical wrist drop.
    /// Recheck 7.5 seconds into a 15 s verification. The original validity
    /// deadline remains authoritative until another read succeeds.
    public static func recheckTime(verifiedUntil: ContinuousClock.Instant) -> ContinuousClock.Instant {
        verifiedUntil - .milliseconds(7500)
    }

    /// A hidden, expired ticket cannot dial. Defer cleanup until wake so
    /// the expiry timer never initiates a network request while asleep.
    @discardableResult public func transition(to value: Visibility, eligible: Bool, allocating: Bool = false,
                                               at now: ContinuousClock.Instant = .now) -> Bool {
        guard !cancelled, !confirmed else { return false }
        let held = serverDeadline != nil
        guard eligible, value != .background || held || allocating,
              (held && value != .active) || deadline.map({ now < $0 }) ?? true,
              inactiveUntil.map({ now < $0 }) ?? true else {
            cancel(); return false
        }
        let resumed = visibility != .active && value == .active
        visibility = value
        if !held && !allocating && value == .inactive && inactiveUntil == nil {
            let until = now + .seconds(12)
            inactiveUntil = min(deadline ?? until, until)
        }
        if value == .active {
            inactiveUntil = nil
            visibilityWaiter?.finish()
            // A wake may arrive while the first check is still in flight.
            // The single consumer will decide using its eventual result.
            if resumed && held { wakeCount += 1 }
            if resumed && !resumeQueued && (held || (requestedRecheck && !resumeUsed)) {
                resumeQueued = true
                signal.continuation.yield(.resumeRecheck)
            }
        }
        return true
    }

    /// Park new HTTP work while dark. One operation owns this window. A tap
    /// queued during wake is consumed only by next(), never by this waiter.
    public func awaitVisible(until limit: ContinuousClock.Instant? = nil) async throws {
        let end = [limit, deadline].compactMap { $0 }.min()
        while visibility != .active && !cancelled {
            try Task.checkCancellation()
            if let end, ContinuousClock.now >= end { throw CancellationError() }
            let wake = AsyncStream<Void>.makeStream()
            visibilityWaiter = wake.continuation
            let timeout = Task {
                guard let end else { return }
                do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
                wake.continuation.finish()
            }
            for await _ in wake.stream { break }
            timeout.cancel(); visibilityWaiter = nil
        }
        try Task.checkCancellation()
        guard !cancelled, end.map({ ContinuousClock.now < $0 }) ?? true else { throw CancellationError() }
    }
    public let maximum: ContinuousClock.Instant?
    private var deadline: ContinuousClock.Instant?
    private let signal = AsyncStream<Action>.makeStream()
    private var confirmed = false
    private var cancelled = false
    private var requestedRenewal = false
    private var requestedRecheck = false
    private var resumeQueued = false
    private var resumeUsed = false
    private var waiting = false

    public init(until deadline: ContinuousClock.Instant? = nil) {
        maximum = deadline; self.deadline = deadline
    }

    @discardableResult public func confirm(at tap: ContinuousClock.Instant = .now) -> Bool {
        guard !confirmed, !cancelled, visibility == .active,
              deadline.map({ tap < $0 }) ?? true else { return false }
        confirmed = true
        signal.continuation.yield(.dial(tap))
        signal.continuation.finish()
        return true
    }

    public func cancel() {
        cancelled = true
        visibilityWaiter?.finish()
        signal.continuation.finish()
    }

    public func wait(until expires: ContinuousClock.Instant? = nil) async throws -> ContinuousClock.Instant {
        guard let expiry = expires ?? deadline,
              case let .dial(tap) = try await next(expires: expiry) else { throw CancellationError() }
        return tap
    }

    public func next(expires: ContinuousClock.Instant, renewAt: ContinuousClock.Instant? = nil,
                     recheckAt: ContinuousClock.Instant? = nil,
                     resumeCheckAfter: ContinuousClock.Instant? = nil,
                     followUpAt: ContinuousClock.Instant? = nil) async throws -> Action {
        guard !waiting, !cancelled else { throw CancellationError() }
        let deadline = min(maximum ?? expires, serverDeadline ?? expires, expires)
        self.deadline = deadline
        let held = serverDeadline != nil
        guard ContinuousClock.now < deadline || (held && visibility != .active) else {
            cancel(); throw CancellationError()
        }
        waiting = true
        let renewal = requestedRenewal ? nil : renewAt.flatMap { $0 < deadline ? $0 : nil }
        // One scheduled check per reservation. Never let a speculative read
        // consume the final four seconds before a renewal or expiry.
        let recheck = requestedRecheck ? nil : recheckAt.flatMap {
            max(.now, $0) + .seconds(4) < (renewal ?? deadline) ? $0 : nil
        }
        // Share one follow-up between waking up and a long, continuously
        // visible wait. Never start another loop after transient failure.
        let followUp = requestedRecheck && !resumeUsed ? followUpAt.flatMap {
            max(.now, $0) + .seconds(4) < (renewal ?? deadline) ? $0 : nil
        } : nil
        let wake = recheck ?? followUp ?? renewal ?? deadline
        let timer = Task {
            do { try await Task.sleep(until: wake, clock: .continuous) } catch { return }
            guard !Task.isCancelled, !confirmed, !cancelled,
                  !held || visibility == .active else { return }
            if recheck != nil {
                signal.continuation.yield(.recheck)
            } else if followUp != nil {
                signal.continuation.yield(.expiryRecheck)
            } else if renewal != nil {
                requestedRenewal = true
                signal.continuation.yield(.renew)
            } else { cancel() }
        }
        defer { timer.cancel(); waiting = false }
        for await event in signal.stream {
            try Task.checkCancellation()
            if held && visibility != .active {
                if event == .resumeRecheck { resumeQueued = false }
                continue
            }
            guard !cancelled, ContinuousClock.now < deadline else { break }
            switch event {
            case .expiryRecheck:
                guard !confirmed, !resumeUsed else { continue }
                // Do not block a due renewal while the display is dark.
                // The controller parks HTTP work until visibility returns.
                resumeUsed = true
                return event
            case .resumeRecheck:
                resumeQueued = false
                if held {
                    guard !confirmed else { continue }
                    // Every real wake checks the current ticket and identity.
                    // Consume any idle recheck that became due in the dark.
                    requestedRecheck = true
                    resumeUsed = true
                    return event
                }
                guard !confirmed, !resumeUsed, visibility == .active,
                      let resumeCheckAfter, ContinuousClock.now >= resumeCheckAfter,
                      ContinuousClock.now + .seconds(4) < (renewal ?? deadline) else { continue }
                resumeUsed = true
                return event
            case .recheck where confirmed, .renew where confirmed: continue
            case .recheck, .renew:
                try await awaitVisible(until: deadline)
                if confirmed { continue }
                if event == .recheck {
                    requestedRecheck = true
                    return event
                }
                // Buffer the tap even if the old ticket expires in flight.
                // The next wait rechecks the actual response before delivery.
                self.deadline = maximum
                return event
            case .dial(let tap):
                cancel()
                guard tap < deadline else { throw CancellationError() }
                return event
            }
        }
        cancel()
        throw CancellationError()
    }
}
