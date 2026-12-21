import Foundation

/// A prior thread can guide a speculative GET, never authorize allocation.
/// The returned identity always comes from a fresh primary response.
public struct DotVoiceVerification: Sendable {
    public struct Target: Equatable, Sendable {
        private let dotHash: String
        let threadID: String
        public init(_ dot: DotIdentity) {
            dotHash = DotHTTPClient.sha256(Data(dot.dotID.utf8)); threadID = dot.threadID
        }
        public init(dotHash: String, threadID: String) throws {
            guard DotIdentity.isHash(dotHash), DotIdentity.safeIdentifier(threadID) else {
                throw DotError.identityMismatch
            }
            self.dotHash = dotHash; self.threadID = threadID
        }
    }

    /// Artwork URLs may rotate between two reads of the same room. Exclude
    /// them from the short-lived preparation cache and its equality check.
    public struct ContextTarget: Equatable, Sendable {
        private let target: Target
        private let room: DotIdentity.Room
        public init(_ dot: DotIdentity) { target = Target(dot); room = dot.contextRoom }
    }

    public let dot: DotIdentity
    public let mode: String
    private let started, finished: ContinuousClock.Instant
    private let lookupMS, threadMS: Int

    public var preparationDeadline: ContinuousClock.Instant { finished.advanced(by: .seconds(15)) }

    public func timings(tappedAt tap: ContinuousClock.Instant) -> [String: Int] {
        ["lead_ms": Self.ms(started, tap), "lookup_ms": lookupMS, "thread_ms": threadMS,
         "total_ms": Self.ms(started, finished), "after_tap_ms": Self.ms(tap, finished)]
    }

    private static func ms(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> Int {
        let time = from.duration(to: to).components
        return max(0, Int(time.seconds * 1_000 + time.attoseconds / 1_000_000_000_000_000))
    }

    /// A single budget covers discovery AND thread verification, including
    /// serial fallbacks. Cancellation propagates to both URLSession GETs.
    public static func boundedRead<T: Sendable>(limit: Duration = .seconds(4),
        _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let deadline = ContinuousClock.now.advanced(by: limit)
        return try await withThrowingTaskGroup(of: T.self) { group in
            defer { group.cancelAll() }
            group.addTask { try Task.checkCancellation(); return try await operation() }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                throw DotError.timeout
            }
            guard let value = try await group.next() else { throw CancellationError() }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw DotError.timeout }
            return value
        }
    }

    public static func retryableRead(_ error: Error) -> Bool {
        if error as? DotError == .timeout { return true }
        guard let error = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(error.code)
    }

    private enum Read: Sendable {
        case discovery(DotIdentity, ContinuousClock.Instant)
        case phone(Target?)
    }

    public static func run(hint: Target?, incoming: AsyncStream<Target>? = nil,
                           discover: @escaping @Sendable () async throws -> DotIdentity,
                           verify: @Sendable (Target) async throws -> Void) async throws -> Self {
        @Sendable func verifyTimed(_ target: Target) async throws -> Int {
            try Task.checkCancellation()
            let start = ContinuousClock.now
            try await verify(target)
            try Task.checkCancellation()
            return ms(start, .now)
        }
        try Task.checkCancellation()
        let start = ContinuousClock.now
        let dot: DotIdentity
        let lookupMS: Int
        // Never put discovery on hold for the phone. Cancelling the stream
        // listener does not wait for a WatchConnectivity reply or its timeout.
        if hint == nil, let incoming {
            return try await withThrowingTaskGroup(of: Read.self) { group in
                defer { group.cancelAll() }
                group.addTask { .discovery(try await discover(), .now) }
                group.addTask {
                    for await value in incoming { return .phone(value) }
                    return .phone(nil)
                }
                while let first = try await group.next() {
                    switch first {
                    case .phone(nil): continue
                    case .phone(let target?):
                        async let checked = verifyTimed(target)
                        guard case .discovery(let current, let at) = try await group.next() else { throw DotError.invalidResponse }
                        let matches = Target(current) == target
                        let duration: Int
                        if matches { duration = try await checked }
                        else { duration = try await verifyTimed(Target(current)) }
                        try Task.checkCancellation()
                        return Self(dot: current, mode: matches ? "phone_parallel" : "phone_changed", started: start,
                                    finished: .now, lookupMS: ms(start, at), threadMS: duration)
                    case .discovery(let current, let at):
                        group.cancelAll()
                        let duration = try await verifyTimed(Target(current))
                        return Self(dot: current, mode: "serial", started: start, finished: .now,
                                    lookupMS: ms(start, at), threadMS: duration)
                    }
                }
                throw CancellationError()
            }
        }
        if let hint {
            async let checked = verifyTimed(hint)
            dot = try await discover()
            lookupMS = ms(start, .now)
            try Task.checkCancellation()
            if Target(dot) == hint {
                let threadMS = try await checked
                try Task.checkCancellation()
                return Self(dot: dot, mode: "parallel", started: start, finished: .now,
                            lookupMS: lookupMS, threadMS: threadMS)
            }
            // Scope exit cancels and joins the obsolete check, even if it failed.
        } else {
            dot = try await discover()
            lookupMS = ms(start, .now)
        }
        let threadMS = try await verifyTimed(Target(dot))
        return Self(dot: dot, mode: hint == nil ? "serial" : "changed", started: start,
                    finished: .now, lookupMS: lookupMS, threadMS: threadMS)
    }
}
