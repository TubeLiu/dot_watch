import Testing
@testable import DotCore

struct VoiceVerificationTests {
    typealias Verification = DotVoiceVerification
    typealias Target = Verification.Target

    private actor Checks {
        var targets: [Target] = []
        func record(_ target: Target) { targets.append(target) }
    }

    @Test func importedHintsAreRestrictedToSafeIdentifiers() throws {
        let hash = String(repeating: "a", count: 64)
        for unsafe in ["../thread", "a/b", "?key", "thread\n", "", String(repeating: "a", count: 129)] {
            #expect(throws: DotError.identityMismatch) { try Target(dotHash: hash, threadID: unsafe) }
        }
        #expect(throws: DotError.identityMismatch) { try Target(dotHash: "invalid", threadID: "thread") }
    }

    @Test func foregroundHintOverlapsButNeverReplacesPrimaryDiscovery() async throws {
        let dot = try DotIdentity(primary: IdentityTests().fixture())
        let checks = Checks()
        let channel = AsyncStream<Target>.makeStream()
        channel.continuation.yield(Target(dot))
        channel.continuation.finish()
        let result = try await Verification.run(hint: nil, incoming: channel.stream) {
            let limit = ContinuousClock.now.advanced(by: .seconds(2))
            while await checks.targets.isEmpty {
                guard ContinuousClock.now < limit else { throw DotError.invalidResponse }
                try await Task.sleep(for: .milliseconds(5))
            }
            return dot
        } verify: { await checks.record($0) }
        #expect(result.mode == "phone_parallel" && result.dot == dot)
        #expect(await checks.targets == [Target(dot)])
    }

    @Test func silentPhoneDoesNotHoldUpDiscovery() async throws {
        let dot = try DotIdentity(primary: IdentityTests().fixture())
        let checks = Checks()
        let channel = AsyncStream<Target>.makeStream()
        let fallback = Task {
            try? await Task.sleep(for: .seconds(2))
            channel.continuation.finish()
        }
        defer { fallback.cancel() }
        let start = ContinuousClock.now
        let result = try await Verification.run(hint: nil, incoming: channel.stream) { dot } verify: { await checks.record($0) }
        #expect(start.duration(to: .now) < .seconds(1))
        #expect(result.mode == "serial")
        #expect(await checks.targets == [Target(dot)])
    }

    @Test func obsoletePhoneReplyNeverVerifiesTheWrongThread() async throws {
        let dot = try DotIdentity(primary: IdentityTests().fixture())
        let stale = try Target(dotHash: String(repeating: "a", count: 64), threadID: "obsolete")
        let checks = Checks()
        let channel = AsyncStream<Target>.makeStream()
        channel.continuation.yield(stale); channel.continuation.finish()
        let result = try await Verification.run(hint: nil, incoming: channel.stream) {
            let limit = ContinuousClock.now.advanced(by: .seconds(2))
            while await checks.targets.isEmpty {
                guard ContinuousClock.now < limit else { throw DotError.invalidResponse }
                try await Task.sleep(for: .milliseconds(5))
            }
            return dot
        } verify: { target in
            await checks.record(target)
            if target == stale { throw DotError.http(404) }
        }
        #expect(result.mode == "phone_changed" && result.dot == dot)
        #expect(await checks.targets == [stale, Target(dot)])
    }

    @Test func noHintVerifiesTheNewlyDiscoveredThread() async throws {
        let dot = try DotIdentity(primary: IdentityTests().fixture())
        let checks = Checks()
        let result = try await Verification.run(hint: nil) { dot } verify: { await checks.record($0) }
        #expect(result.mode == "serial" && result.dot == dot)
        #expect(await checks.targets == [Target(dot)])
    }

    @Test func matchingHintOverlapsBothReadsAndRechecksTheThread() async throws {
        let dot = try DotIdentity(primary: IdentityTests().fixture())
        let checks = Checks()
        let result = try await Verification.run(hint: Target(dot)) {
            // Only concurrent reads can make progress here. Bound a regression.
            let limit = ContinuousClock.now.advanced(by: .seconds(2))
            while await checks.targets.isEmpty {
                guard ContinuousClock.now < limit else { throw DotError.invalidResponse }
                try await Task.sleep(for: .milliseconds(2))
            }
            return dot
        } verify: { await checks.record($0) }
        #expect(result.mode == "parallel" && result.dot == dot)
        #expect(await checks.targets == [Target(dot)])
        let timing = result.timings(tappedAt: .now.advanced(by: .seconds(1)))
        #expect(timing["after_tap_ms"] == 0 && (timing["lead_ms"] ?? 0) >= 1000)
        #expect(Set(timing.keys) == ["lead_ms", "total_ms", "after_tap_ms", "lookup_ms", "thread_ms"])
    }

    @Test func changedThreadRequiresItsOwnSuccessfulCheck() async throws {
        let previous = try DotIdentity(primary: IdentityTests().fixture())
        var root = try IdentityTests().fixture().object!
        var selection = root["selection"]!.object!, profile = root["profile"]!.object!
        selection["thread_id"] = .string("next-thread")
        profile["active_root_thread_id"] = selection["thread_id"]
        root["selection"] = .object(selection); root["profile"] = .object(profile)
        let current = try DotIdentity(primary: .object(root))
        let checks = Checks()
        let result = try await Verification.run(hint: Target(previous)) { current } verify: { target in
            if target == Target(previous) { throw DotError.http(404) }
            await checks.record(target)
        }
        #expect(result.mode == "changed" && result.dot == current)
        #expect(await checks.targets == [Target(current)])
        await #expect(throws: DotError.identityMismatch) {
            try await Verification.run(hint: Target(previous)) { current } verify: { target in
                if target == Target(current) { throw DotError.identityMismatch }
            }
        }
    }

    @Test func successOfEitherReadAloneCannotAuthorizeTheCall() async throws {
        let dot = try DotIdentity(primary: IdentityTests().fixture())
        await #expect(throws: DotError.http(401)) {
            try await Verification.run(hint: Target(dot)) { dot } verify: { _ in throw DotError.http(401) }
        }
        await #expect(throws: DotError.identityMismatch) {
            try await Verification.run(hint: Target(dot)) { throw DotError.identityMismatch } verify: { _ in }
        }
    }
}
