import Testing
import DotCompanion

@MainActor struct VoiceStartupTests {
    typealias Read = VoicePreflight<String, Int>

    @Test func everyDialRequiresBothCallKitPermissionAndActiveAudio() {
        for _ in 0..<4 {
            for performed in [true, false] {
                for active in [true, false] {
                    #expect(!VoiceTransportStart.canStartUDP(performed: performed, audioActive: active, stopped: true))
                }
            }
            #expect(!VoiceTransportStart.canStartUDP(performed: false, audioActive: false, stopped: false))
            #expect(!VoiceTransportStart.canStartUDP(performed: true, audioActive: false, stopped: false))
            #expect(!VoiceTransportStart.canStartUDP(performed: false, audioActive: true, stopped: false))
            #expect(VoiceTransportStart.canStartUDP(performed: true, audioActive: true, stopped: false))
        }
    }

    @Test func performedCallReleasesOnlyOneTransportWaiter() async throws {
        let gate = VoiceTransportStart()
        gate.allow(.callPerformed)
        gate.allow(.audioReady)
        #expect(try await gate.wait() == .callPerformed)
        await #expect(throws: CancellationError.self) { try await gate.wait() }
        let fallback = VoiceTransportStart()
        let waiting = Task { @MainActor in try await fallback.wait() }
        await Task.yield()
        fallback.allow(.audioReady)
        #expect(try await waiting.value == .audioReady)
    }

    @Test func endRevokesTransportBeforeAndAfterSystemCallback() async throws {
        let cancelled = VoiceTransportStart()
        let waiting = Task { @MainActor in try await cancelled.wait() }
        await Task.yield()
        cancelled.cancel()
        cancelled.allow(.callPerformed)
        await #expect(throws: CancellationError.self) { try await waiting.value }
        let buffered = VoiceTransportStart()
        buffered.allow(.callPerformed)
        buffered.cancel()
        await #expect(throws: CancellationError.self) { try await buffered.wait() }
    }

    @Test func readyTicketSurvivesHoursOfSleepAndNeverDialsWhileHidden() async throws {
        let now = ContinuousClock.now, end = now + .seconds(18_000)
        let window = VoiceDialWindow()
        window.holdTicket(until: end)
        #expect(window.transition(to: .inactive, eligible: true, at: now + .seconds(4)))
        #expect(window.inactiveUntil == nil)
        #expect(window.transition(to: .inactive, eligible: true, at: now + .seconds(90)))
        #expect(window.transition(to: .background, eligible: true, at: now + .seconds(900)))
        let tap = end - .seconds(1)
        #expect(!window.confirm(at: tap))
        #expect(window.transition(to: .active, eligible: true, at: tap))
        #expect(window.confirm(at: tap))
        #expect(try await window.wait() == tap)
    }

    @Test func wakingNeverExtendsServerDeadlineOrBypassesRevocation() {
        let now = ContinuousClock.now, end = now + .seconds(60)
        for mode in 0...2 {
            let window = VoiceDialWindow()
            window.holdTicket(until: end)
            window.holdTicket(until: end + .seconds(600))
            window.transition(to: .inactive, eligible: true, at: now + .seconds(29))
            #expect(window.serverDeadline == end)
            switch mode {
            case 0: #expect(!window.transition(to: .background, eligible: false))
            case 1: #expect(!window.transition(to: .active, eligible: false))
            default: #expect(!window.transition(to: .active, eligible: true, at: end))
            }
            #expect(!window.confirm())
        }
        let unready = VoiceDialWindow()
        unready.transition(to: .inactive, eligible: true, at: now)
        #expect(unready.inactiveUntil == now + .seconds(12))
        unready.holdTicket(until: end)
        #expect(unready.inactiveUntil == nil)
        #expect(unready.transition(to: .active, eligible: true, at: end - .seconds(1)))
    }

    @Test func pendingAllocationFinishesInBackgroundAndFastTapRetainsWakeSignal() async throws {
        let now = ContinuousClock.now
        let window = VoiceDialWindow()
        #expect(window.transition(to: .inactive, eligible: true, allocating: true))
        #expect(window.transition(to: .background, eligible: true, allocating: true))
        #expect(window.inactiveUntil == nil)
        window.holdTicket(until: now + .seconds(240))
        #expect(!window.confirm())
        #expect(window.transition(to: .active, eligible: true, at: now + .seconds(90)))
        let tap = now + .seconds(91)
        #expect(window.confirm(at: tap))
        #expect(try await window.wait() == tap)
        #expect(window.wakeCount == 1 && !window.confirm())
    }

    @Test func hiddenReservationCanAlwaysBeCancelledOrRevoked() async throws {
        for revoke in [true, false] {
            let window = VoiceDialWindow()
            let end = ContinuousClock.now + .seconds(18_000)
            window.holdTicket(until: end)
            window.transition(to: .background, eligible: true)
            let pending = Task { @MainActor in try await window.next(expires: end) }
            await Task.yield()
            if revoke { #expect(!window.transition(to: .background, eligible: false)) }
            else { window.cancel() }
            await #expect(throws: CancellationError.self) { try await pending.value }
            #expect(!window.transition(to: .active, eligible: true))
            #expect(!window.confirm())
        }
    }

    @Test func everyWakeRechecksOnceEvenAfterBothForegroundReads() async throws {
        let now = ContinuousClock.now, end = now + .seconds(18_000)
        let window = VoiceDialWindow()
        window.holdTicket(until: end)
        #expect(try await window.next(expires: end, recheckAt: now) == .recheck)
        #expect(try await window.next(expires: end, followUpAt: now) == .expiryRecheck)
        for count in 1...3 {
            window.transition(to: .dimmed, eligible: true)
            window.transition(to: .inactive, eligible: true)
            window.transition(to: .background, eligible: true)
            window.transition(to: .active, eligible: true)
            window.transition(to: .active, eligible: true)
            #expect(try await window.next(expires: end) == .resumeRecheck)
            #expect(window.wakeCount == count)
        }
        #expect(window.confirm(at: now + .seconds(800)))
        #expect(try await window.wait() == now + .seconds(800))
    }

    @Test func darkReservationParksDueMaintenanceAndExpiredTicketUntilWake() async throws {
        for expired in [true, false] {
            let now = ContinuousClock.now, end = now + (expired ? .milliseconds(30) : .seconds(3600))
            let window = VoiceDialWindow()
            window.holdTicket(until: end)
            window.transition(to: .background, eligible: true)
            let wake = Task { @MainActor in
                try await Task.sleep(for: .milliseconds(70))
                #expect(window.transition(to: .active, eligible: true) == !expired)
            }
            if expired {
                await #expect(throws: CancellationError.self) { try await window.next(expires: end, recheckAt: now) }
                #expect(!window.confirm())
            } else {
                #expect(try await window.next(expires: end, recheckAt: now) == .resumeRecheck)
                #expect(window.visibility == .active)
            }
            #expect(ContinuousClock.now >= now + .milliseconds(70))
            try await wake.value
            window.cancel()
        }
    }

    @Test func longWaitSharesOneCheckBetweenExpiryAndResume() async throws {
        for wakeFirst in [true, false] {
            let now = ContinuousClock.now, end = now + .seconds(45)
            let window = VoiceDialWindow(until: end)
            #expect(try await window.next(expires: end, recheckAt: now) == .recheck)
            if wakeFirst {
                window.transition(to: .dimmed, eligible: true)
                window.transition(to: .active, eligible: true)
            }
            let action = try await window.next(expires: end, resumeCheckAfter: now, followUpAt: now + .milliseconds(25))
            #expect(action == (wakeFirst ? .resumeRecheck : .expiryRecheck))
            window.transition(to: .inactive, eligible: true)
            window.transition(to: .active, eligible: true)
            let tap = ContinuousClock.now
            let user = Task { @MainActor in
                try await Task.sleep(for: .milliseconds(25))
                #expect(window.confirm(at: tap))
            }
            #expect(try await window.next(expires: end, resumeCheckAfter: now, followUpAt: now) == .dial(tap))
            try await user.value
        }
    }

    @Test func identityFollowUpCannotDelayAnUrgentRenewal() async throws {
        let now = ContinuousClock.now, end = now + .seconds(45)
        let window = VoiceDialWindow(until: end)
        #expect(try await window.next(expires: end, recheckAt: now) == .recheck)
        #expect(try await window.next(expires: end, renewAt: now + .milliseconds(50), followUpAt: now) == .renew)
        window.cancel()
    }

    private let warm: [String: Any] = ["type": "session.warmed", "session_id": "live_fixture"]
    private let start: [String: Any] = ["type": "session.started", "session": ["id": "live_fixture"]]
    private func application(_ type: String, code: String = "") -> [String: Any] {
        ["type": "application.event", "event": ["type": type, "session_id": "live_fixture", "error": ["code": code]]]
    }

    @Test func silenceSwitchUsesTheSameOpportunityAndNeverAuthorizesCapture() {
        var gate = VoiceMediaGate(live: true)
        gate.complete(.transport)
        gate.submittedBootstrap(for: "live_fixture")
        _ = gate.receive(warm)
        #expect(gate.startupSilenceStep(enabled: true, dialed: false, sent: 0, failed: false) == .skip)
        #expect(gate.startupSilenceStep(enabled: false, dialed: true, sent: 0, failed: false) == .observe)
        #expect(gate.startupSilenceStep(enabled: true, dialed: true, sent: 0, failed: false) == .send)
        #expect(gate.startupSilenceStep(enabled: true, dialed: true, sent: 500, failed: false) == .skip)
        #expect(gate.startupSilenceStep(enabled: true, dialed: true, sent: 1, failed: true) == .skip)
        #expect(!gate.canSend)
        _ = gate.receive(start)
        #expect(gate.startupSilenceStep(enabled: true, dialed: true, sent: 2, failed: false) == .skip)
    }

    @Test func syntheticSilenceRequiresMatchingWarmAndEndsOnStartOrClose() {
        for legacy in [false, true] {
            var gate = VoiceMediaGate(live: !legacy)
            gate.complete(.transport)
            _ = gate.receive(warm)
            #expect(!gate.canSendStartupSilence)
            gate.submittedBootstrap(for: "live_fixture")
            #expect(!gate.canSendStartupSilence)
            _ = gate.receive(warm)
            #expect(gate.canSendStartupSilence == !legacy && !gate.canSend)
            _ = gate.receive(start)
            #expect(!gate.canSendStartupSilence && gate.canSend == !legacy)
            gate.close()
            #expect(!gate.canSendStartupSilence && !gate.canSend)
        }
    }

    @Test func reorderedOrRejectedSessionCannotOpenSilencePath() {
        var gate = VoiceMediaGate(live: true)
        gate.complete(.transport)
        gate.submittedBootstrap(for: "live_fixture")
        var mismatch = gate, denied = gate
        _ = gate.receive(start)
        #expect(!gate.canSendStartupSilence && !gate.canSend)
        _ = gate.receive(warm)
        #expect(gate.canSend && !gate.canSendStartupSilence)
        _ = mismatch.receive(["type": "session.warmed", "session_id": "live_other"])
        #expect(!mismatch.canSendStartupSilence && !mismatch.canReceive)
        _ = denied.receive(warm)
        _ = denied.receive(application("error", code: "invalid_session"))
        #expect(!denied.canSendStartupSilence && !denied.canSend)
    }

    @Test func dimmedReservationSurvivesTwentySecondDialWithoutExtendingItsBudget() async throws {
        let start = ContinuousClock.now, end = start + .seconds(45)
        let window = VoiceDialWindow(until: end)
        let tap = start + .seconds(22)
        #expect(window.transition(to: .dimmed, eligible: true, at: start + .seconds(15)))
        #expect(!window.confirm(at: start + .seconds(16)))
        #expect(window.inactiveUntil == nil)
        #expect(window.transition(to: .inactive, eligible: true, at: start + .seconds(16)))
        #expect(window.transition(to: .active, eligible: true, at: tap))
        #expect(window.confirm(at: tap))
        #expect(try await window.next(expires: end) == .dial(tap))
        #expect(window.maximum == end && !window.confirm())
    }

    @Test func repeatedInactiveNotificationsDoNotExtendGraceEvenWhenTimerWasSuspended() {
        let start = ContinuousClock.now, end = start + .seconds(45)
        let window = VoiceDialWindow(until: end)
        #expect(window.transition(to: .inactive, eligible: true, at: start + .seconds(15)))
        #expect(window.transition(to: .inactive, eligible: true, at: start + .seconds(23)))
        #expect(window.inactiveUntil == start + .seconds(27))
        #expect(!window.transition(to: .active, eligible: true, at: start + .seconds(27)))
        #expect(!window.confirm())
        let short = VoiceDialWindow(until: end)
        #expect(short.transition(to: .inactive, eligible: true, at: end - .seconds(3)))
        #expect(short.inactiveUntil == end)
        #expect(!short.transition(to: .active, eligible: true, at: end))
    }

    @Test func daylightRestoresOnlyAnEligibleReservation() async throws {
        for mode in 0...2 {
            let now = ContinuousClock.now, end = now + .seconds(45)
            let window = VoiceDialWindow(until: end)
            #expect(window.transition(to: .dimmed, eligible: true))
            let waiting = Task { @MainActor in try await window.awaitVisible(until: end) }
            await Task.yield()
            switch mode {
            case 0: #expect(!window.transition(to: .background, eligible: true))
            case 1: #expect(!window.transition(to: .active, eligible: false))
            default: window.cancel()
            }
            await #expect(throws: CancellationError.self) { try await waiting.value }
            #expect(!window.transition(to: .active, eligible: true))
            #expect(!window.confirm())
        }
    }

    @Test func hiddenMaintenanceWaitsForWakeAndDoesNotSwallowAQueuedTap() async throws {
        for renew in [false, true] {
            let now = ContinuousClock.now, end = now + .seconds(45)
            let window = VoiceDialWindow(until: end)
            #expect(window.transition(to: .dimmed, eligible: true))
            let wake = Task { @MainActor in
                try await Task.sleep(for: .milliseconds(30))
                #expect(window.transition(to: .active, eligible: true))
                return window.confirm(at: now + .seconds(20))
            }
            let action = try await window.next(expires: end, renewAt: renew ? now : nil, recheckAt: now)
            #expect(try await wake.value)
            #expect(action == .dial(now + .seconds(20)))
        }
    }

    @Test func earlyReadIsDueAtSevenAndAHalfSecondsAndCanRunOnResume() async throws {
        let now = ContinuousClock.now, end = now + .seconds(45)
        let due = VoiceDialWindow.recheckTime(verifiedUntil: now + .seconds(15))
        #expect(due == now + .milliseconds(7500))
        let window = VoiceDialWindow(until: end)
        #expect(window.transition(to: .dimmed, eligible: true))
        let wake = Task { @MainActor in
            try await Task.sleep(for: .milliseconds(30))
            window.transition(to: .active, eligible: true)
        }
        let event = try await window.next(expires: end, recheckAt: now)
        #expect(window.visibility == .active && event == .recheck)
        try await wake.value
        window.cancel()
    }

    @Test func wakeWhileReadInFlightCanRecoverOnceAndShareTheTap() async throws {
        let now = ContinuousClock.now, end = now + .seconds(45)
        let window = VoiceDialWindow(until: end)
        #expect(try await window.next(expires: end, recheckAt: now) == .recheck)
        // Resume before a failed read has unwound. Repeated active updates
        // must not cause extra work or a synthetic dial.
        window.transition(to: .dimmed, eligible: true)
        window.transition(to: .active, eligible: true)
        window.transition(to: .active, eligible: true)
        #expect(try await window.next(expires: end, resumeCheckAfter: .now) == .resumeRecheck)
        window.transition(to: .inactive, eligible: true)
        window.transition(to: .active, eligible: true)
        let tap = ContinuousClock.now
        let user = Task { @MainActor in
            try await Task.sleep(for: .milliseconds(30))
            #expect(window.confirm(at: tap))
        }
        #expect(try await window.next(expires: end, resumeCheckAfter: now) == .dial(tap))
        try await user.value
        #expect(!window.confirm())
    }

    @Test func validReadSkipsWakeButLaterExpiredReadCanUseIt() async throws {
        let now = ContinuousClock.now, end = now + .seconds(45)
        let window = VoiceDialWindow(until: end)
        #expect(try await window.next(expires: end, recheckAt: now) == .recheck)
        window.transition(to: .dimmed, eligible: true)
        window.transition(to: .active, eligible: true)
        let validUntil = ContinuousClock.now + .milliseconds(150)
        let later = Task { @MainActor in
            try await Task.sleep(until: validUntil, clock: .continuous)
            window.transition(to: .inactive, eligible: true)
            window.transition(to: .active, eligible: true)
        }
        let action = try await window.next(expires: end, resumeCheckAfter: validUntil)
        #expect(action == .resumeRecheck && ContinuousClock.now >= validUntil)
        try await later.value
        window.cancel()
    }

    @Test func wakeRecheckYieldsToDialRenewalAndRevocation() async throws {
        for mode in 0...2 {
            let now = ContinuousClock.now, end = now + .seconds(45)
            let window = VoiceDialWindow(until: end)
            #expect(try await window.next(expires: end, recheckAt: now) == .recheck)
            window.transition(to: .dimmed, eligible: true)
            window.transition(to: .active, eligible: true)
            switch mode {
            case 0:
                let tap = ContinuousClock.now
                #expect(window.confirm(at: tap))
                #expect(try await window.next(expires: end, resumeCheckAfter: now) == .dial(tap))
            case 1:
                #expect(try await window.next(expires: end, renewAt: .now, resumeCheckAfter: now) == .renew)
            default:
                #expect(!window.transition(to: .active, eligible: false))
                await #expect(throws: CancellationError.self) {
                    try await window.next(expires: end, resumeCheckAfter: now)
                }
            }
        }
    }

    @Test func dimmingCannotExtendTicketLifetimeOrIgnoreTaskCancellation() async throws {
        let end = ContinuousClock.now + .seconds(45)
        let window = VoiceDialWindow(until: end)
        #expect(window.transition(to: .dimmed, eligible: true))
        await #expect(throws: CancellationError.self) {
            try await window.next(expires: .now + .milliseconds(35), renewAt: .now)
        }
        #expect(!window.transition(to: .active, eligible: true))
        let parked = VoiceDialWindow(until: end)
        parked.transition(to: .inactive, eligible: true)
        let waiter = Task { @MainActor in try await parked.awaitVisible(until: end) }
        await Task.yield()
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
    }

    @Test func idleRecheckNeverActsAsADialAndCanJoinOneTap() async throws {
        let now = ContinuousClock.now, end = now + .seconds(45)
        let window = VoiceDialWindow(until: end)
        #expect(try await window.next(expires: end, recheckAt: now) == .recheck)
        let tap = ContinuousClock.now
        #expect(window.confirm(at: tap))
        #expect(try await window.next(expires: end, recheckAt: now) == .dial(tap))
        #expect(!window.confirm())
    }

    @Test func recheckDoesNotRepeatAndDoesNotDisplaceRenewal() async throws {
        let now = ContinuousClock.now, end = now + .seconds(45)
        let window = VoiceDialWindow(until: end)
        #expect(try await window.next(expires: end, recheckAt: now) == .recheck)
        // The second recheck would fit, but was consumed. The tap wakes this wait.
        let tap = Task { @MainActor in
            try await Task.sleep(for: .milliseconds(30))
            return window.confirm()
        }
        let event = try await window.next(expires: end, recheckAt: now)
        #expect(try await tap.value)
        guard case .dial = event else { Issue.record("Idle verification repeated"); return }
        let short = VoiceDialWindow(until: end)
        #expect(try await short.next(expires: end, renewAt: now + .milliseconds(20), recheckAt: now) == .renew)
        #expect(try await short.next(expires: end, recheckAt: now) == .recheck)
        short.cancel()
        #expect(!short.confirm())
        await #expect(throws: CancellationError.self) { try await short.next(expires: end) }
    }

    @Test func clickAndExpiryBeatSpeculativeIdentityRead() async throws {
        let now = ContinuousClock.now, end = now + .seconds(45)
        let tapped = VoiceDialWindow(until: end)
        #expect(tapped.confirm(at: now))
        #expect(try await tapped.next(expires: end, recheckAt: now) == .dial(now))
        let short = VoiceDialWindow(until: end)
        await #expect(throws: CancellationError.self) {
            try await short.next(expires: .now + .milliseconds(20), recheckAt: now)
        }
        #expect(!short.confirm())
    }

    @Test func liveAndLegacyCannotUseEachOthersSignals() {
        var live = VoiceMediaGate(live: true)
        live.complete(.transport)
        live.complete(.attached)
        _ = live.receive(warm)
        _ = live.receive(start)
        #expect(!live.canSend)
        live.submittedBootstrap(for: "live_fixture")
        let warmed = live.receive(warm)
        #expect(warmed == .warmed && !live.canSend)
        let attached = live.receive(application("application.bem.attached"))
        #expect(attached == .attached && !live.canSend)
        let missing = live.receive(["type": "session.started"])
        #expect(missing == .missingID && !live.canSend)
        let started = live.receive(start)
        #expect(started == .started && live.canSend)
        live.close()
        _ = live.receive(start)
        #expect(!live.canSend)
        var legacy = VoiceMediaGate()
        legacy.complete(.transport)
        legacy.submittedBootstrap(for: "live_fixture")
        _ = legacy.receive(warm)
        _ = legacy.receive(start)
        #expect(!legacy.canSend)
        legacy.complete(.attached)
        #expect(legacy.canSend)
    }

    @Test func liveRequiresMatchingSignalsEvenWhenReordered() {
        var gate = VoiceMediaGate(live: true)
        gate.complete(.transport)
        gate.submittedBootstrap(for: "live_fixture")
        gate.submittedBootstrap(for: "live_other")
        _ = gate.receive(start)
        #expect(!gate.canSend)
        _ = gate.receive(warm)
        #expect(gate.canSend)
        let result = gate.receive(["type": "session.closed"])
        #expect(result == .closed && !gate.canSend && !gate.canReceive)
    }

    @Test func liveRejectsForeignCallsAndBootstrapFailuresWithoutLeakingValues() {
        let events: [([String: Any], VoiceMediaGate.LiveEvent)] = [
            (["type": "session.warmed", "session_id": "live_other"], .mismatch),
            (["type": "session.started", "session": ["id": "live_other"]], .mismatch),
            (application("error", code: "invalid_session"), .invalidSession),
            (application("error", code: "call_preparation_changed"), .changed),
            (application("error", code: "private text"), .rejected)
        ]
        for (value, expected) in events {
            var gate = VoiceMediaGate(live: true)
            gate.submittedBootstrap(for: "live_other") // Too early.
            gate.complete(.transport)
            gate.submittedBootstrap(for: "live_fixture")
            let unknown = gate.receive(application("private text"))
            #expect(unknown == .other && !gate.canSend)
            let result = gate.receive(value)
            #expect(result == expected)
            _ = gate.receive(warm)
            _ = gate.receive(start)
            #expect(!gate.canSend && !gate.canReceive)
        }
    }

    @Test func automaticPreparationRequiresOptInAndNeverRepeatedlyReserves() {
        var plan = VoiceAutoPreparation()
        func check(_ expected: Bool, enabled: Bool = true, foreground: Bool = true,
                   eligible: Bool = true, busy: Bool = false) {
            let actual = plan.update(enabled: enabled, foreground: foreground, eligible: eligible, busy: busy)
            #expect(actual == expected)
        }
        check(false, enabled: false)
        check(false, foreground: false, eligible: false)
        check(false, eligible: false)
        check(false, busy: true)
        check(true)
        plan.didStart()
        // Returning from the CallKit overlay alone is not a confirmed end.
        check(false, foreground: false, eligible: false, busy: true)
        check(false)
        check(false)
        check(false, foreground: false, eligible: false)
        check(true)
        check(false, enabled: false)
        check(true)
    }

    @Test func onlyConfirmedConnectedUserCallsCanPrepareTheNextOneOnce() {
        var plan = VoiceAutoPreparation()
        func visit(_ eligible: Bool = true, busy: Bool = false) -> Bool {
            plan.update(enabled: true, foreground: true, eligible: eligible, busy: busy)
        }
        #expect(visit() && !plan.afterCall)
        plan.didStart()
        for flags in [(false,true,true), (true,false,true), (true,true,false)] {
            plan.didFinish(connected: flags.0, acknowledged: flags.1, userEnded: flags.2)
            #expect(!visit() && !plan.afterCall)
        }
        plan.didFinish(connected: true, acknowledged: true, userEnded: true)
        #expect(!visit(false) && !visit(busy: true))
        #expect(visit() && plan.afterCall)
        plan.didStart()
        #expect(!visit() && !plan.afterCall)
        plan.didFinish(connected: false, acknowledged: true, userEnded: false)
        #expect(!visit())
        plan.didFinish(connected: true, acknowledged: true, userEnded: true)
        let disabled = plan.update(enabled: false, foreground: true, eligible: true, busy: false)
        #expect(!disabled)
        #expect(!plan.afterCall)
    }

    @Test func idleWakeBuffersOnlyOneTapUntilAValidReplacement() async throws {
        let now = ContinuousClock.now
        let end = now + .seconds(45)
        let window = VoiceDialWindow(until: end)
        #expect(try await window.next(expires: now + .seconds(2), renewAt: now) == .renew)
        let tap = now + .seconds(3)
        #expect(window.confirm(at: tap))
        #expect(!window.confirm(at: tap))
        #expect(try await window.next(expires: end, renewAt: now) == .dial(tap))
        await #expect(throws: CancellationError.self) { try await window.next(expires: end) }
    }

    @Test func cancelledOrExpiredRenewalNeverDeliversQueuedTap() async throws {
        for cancelled in [false, true] {
            let now = ContinuousClock.now
            let end = now + .seconds(45)
            let window = VoiceDialWindow(until: end)
            #expect(try await window.next(expires: now + .seconds(5), renewAt: now) == .renew)
            #expect(window.confirm())
            if cancelled { window.cancel() }
            let expiry = cancelled ? end : now
            await #expect(throws: CancellationError.self) { try await window.next(expires: expiry) }
        }
    }

    @Test func maintenanceCannotRepeatOrExtendForegroundLimit() async throws {
        let now = ContinuousClock.now
        let window = VoiceDialWindow(until: now + .seconds(10))
        #expect(try await window.next(expires: now + .seconds(1), renewAt: now) == .renew)
        #expect(!window.confirm(at: now + .seconds(10)))
        await #expect(throws: CancellationError.self) {
            try await window.next(expires: .now + .milliseconds(25), renewAt: now)
        }
        #expect(!window.confirm())
    }

    @Test func tapDuringAllocationRequiresUnexpiredResponseAndCannotBeConsumedTwice() async throws {
        let now = ContinuousClock.now
        let early = VoiceDialWindow(until: now + .seconds(30))
        #expect(early.confirm(at: now))
        #expect(try await early.wait(until: now + .seconds(1)) == now)
        #expect(!early.confirm())
        await #expect(throws: CancellationError.self) { try await early.wait() }
        let stale = VoiceDialWindow(until: now + .seconds(30))
        #expect(stale.confirm(at: now))
        await #expect(throws: CancellationError.self) { try await stale.wait(until: now) }
        let unattended = VoiceDialWindow(until: now + .seconds(30))
        await #expect(throws: CancellationError.self) { try await unattended.wait(until: .now + .milliseconds(10)) }
        #expect(!unattended.confirm())
    }

    @Test func readAheadExplainsExpiredChangedAndCancelledReads() async throws {
        let cache = Read(lifetime: .milliseconds(20))
        #expect(cache.status == "not_started")
        cache.prepare(key: "a") { 1 }
        #expect(cache.status == "scheduled")
        try await Task.sleep(for: .milliseconds(60))
        #expect(cache.take(key: "a") == nil && cache.status == "expired")
        cache.prepare(key: "a") { 1 }
        #expect(cache.take(key: "b") == nil && cache.status == "changed")
        cache.prepare(key: "a") { 1 }; cache.invalidate()
        #expect(cache.status == "invalidated")
        cache.prepare(key: "a") { 2 }
        #expect(cache.take(key: "a") != nil && cache.status == "claimed")
    }

    @Test func onlyKnownAudioEventsCanAddDiagnosticNames() {
        #expect(VoiceMediaGate.audioMilestone(for: "output_audio_buffer.started") == "first_output_audio_event")
        #expect(VoiceMediaGate.audioMilestone(for: "response.output_audio.delta") == "first_output_audio_event")
        #expect(VoiceMediaGate.audioMilestone(for: "arbitrary.event.text") == nil)
    }

    @Test func preconnectionCannotActivateByItselfOrTwice() async throws {
        let now = ContinuousClock.now
        let pending = VoiceDialWindow(until: now.advanced(by: .seconds(5)))
        #expect(pending.confirm(at: now))
        #expect(!pending.confirm())
        #expect(try await pending.wait() == now)
        let expired = VoiceDialWindow(until: .now.advanced(by: .milliseconds(20)))
        await #expect(throws: CancellationError.self) { try await expired.wait() }
        #expect(!expired.confirm())
        let revoked = VoiceDialWindow(until: .now.advanced(by: .seconds(15)))
        revoked.cancel()
        #expect(!revoked.confirm())
        await #expect(throws: CancellationError.self) { try await revoked.wait() }
    }

    @Test func preparationAndUserWaitDoNotCountAsDialTime() {
        let origin = ContinuousClock.now
        var timing = VoiceCallTiming(start: origin, preparing: true)
        #expect(timing.milestones["tap_call"] == nil)
        timing.mark("edge_prepared", at: origin.advanced(by: .seconds(2)))
        timing.mark("tap_call", at: origin.advanced(by: .seconds(4)))
        timing.mark("voice_ready", at: origin.advanced(by: .seconds(5)))
        #expect(timing.elapsed("voice_ready", from: "tap_call") == 1000)
        #expect(timing.elapsed("edge_prepared", from: "tap_prepare") == 2000)
    }

    @Test func threadHintRequiresExactGrantAndExpires() {
        let now = ContinuousClock.now
        let hint = VoiceThreadHint(key: "first", target: 11, at: now)
        #expect(hint.status(for: "second", at: now) == .changed)
        #expect(hint.status(for: "first", at: now.advanced(by: .seconds(299))) == .available)
        #expect(hint.status(for: "first", at: now.advanced(by: .seconds(300))) == .expired)
        #expect(hint.value(for: "second", at: now) == nil)
        #expect(hint.value(for: "first", at: now.advanced(by: .seconds(299))) == 11)
        #expect(hint.value(for: "first", at: now.advanced(by: .seconds(300))) == nil)
    }

    @Test func foregroundLookupIsSharedAndConsumedOnce() async throws {
        let cache = Read()
        let tap = ContinuousClock.now
        cache.prepare(key: "same") { 1 }
        cache.prepare(key: "same") { 2 }
        let ticket = try #require(cache.take(key: "same"))
        cache.invalidate() // CallKit took the view out of the foreground.
        let result = try await Read.resolve(ticket, tappedAt: tap) { 3 }
        #expect(result.value == 1 && result.source == "joined")
        #expect(cache.take(key: "same") == nil)
    }

    @Test func completedReadCanBeUsedOnlyDuringItsLifetime() async throws {
        let cache = Read()
        cache.prepare(key: "ready") { 11 }
        let ticket = try #require(cache.take(key: "ready"))
        let ready = try await Read.resolve(ticket, tappedAt: .now.advanced(by: .seconds(10))) { 12 }
        #expect(ready.source == "prefetched" && ready.value == 11)
        let brief = Read(lifetime: .milliseconds(100))
        brief.prepare(key: "brief") { 11 }
        let expired = try #require(brief.take(key: "brief"))
        try await Task.sleep(for: .milliseconds(120))
        let refreshed = try await Read.resolve(expired, tappedAt: .now) { 12 }
        #expect(refreshed.source == "fallback" && refreshed.value == 12)
    }

    @Test func invalidatedExpiredAndChangedIdentityCannotBeUsed() async throws {
        let cache = Read()
        cache.prepare(key: "first") { 1 }
        #expect(cache.take(key: "other") == nil)
        cache.prepare(key: "first") { 2 }
        #expect(cache.take(key: "first", at: .now.advanced(by: .seconds(16))) == nil)
        cache.prepare(key: "first") { 3 }
        cache.invalidate()
        let result = try await Read.resolve(cache.take(key: "first"), tappedAt: .now) { 4 }
        #expect(result.value == 4 && result.source == "live")
    }

    @Test func failedPrecheckRevalidatesAndCannotMaskFailure() async throws {
        struct Failure: Error {}
        let cache = Read()
        cache.prepare(key: "key") { throw Failure() }
        let result = try await Read.resolve(cache.take(key: "key"), tappedAt: .now) { 9 }
        #expect(result.source == "fallback" && result.value == 9)
        cache.prepare(key: "key") { throw Failure() }
        let ticket = cache.take(key: "key")
        await #expect(throws: Failure.self) { try await Read.resolve(ticket, tappedAt: .now) { throw Failure() } }
    }

    @Test func joiningPreflightRetainsItsExpiryAndStartsOneFallback() async throws {
        let cache = Read(lifetime: .milliseconds(100))
        cache.prepare(key: "slow") { try await Task.sleep(for: .seconds(3)); return 1 }
        let ticket = try #require(cache.take(key: "slow"))
        let start = ContinuousClock.now
        let result = try await Read.resolve(ticket, tappedAt: start) { 2 }
        #expect(result.source == "fallback" && result.value == 2)
        #expect(start.duration(to: .now) < .seconds(2))
    }

    @Test func rejectedIdentityDoesNotStartAnotherRead() async throws {
        struct Denied: Error {}
        let cache = Read()
        cache.prepare(key: "rejected") { throw Denied() }
        let ticket = try #require(cache.take(key: "rejected"))
        await #expect(throws: Denied.self) {
            try await Read.resolve(ticket, tappedAt: .now, retryIf: { _ in false }) { 5 }
        }
    }

    @Test func cancellingDialCancelsJoinedLookupWithoutRestart() async throws {
        let cache = Read()
        cache.prepare(key: "key") { try await Task.sleep(for: .seconds(15)); return 1 }
        let ticket = try #require(cache.take(key: "key"))
        let dial = Task { try await Read.resolve(ticket, tappedAt: .now) { 2 } }
        dial.cancel()
        await #expect(throws: CancellationError.self) { try await dial.value }
    }

    @Test func verifiedMediaCanPlayBeforeAttachButCannotSend() {
        var gate = VoiceMediaGate()
        #expect(!gate.canReceive && !gate.canSend)
        gate.complete(.transport)
        #expect(gate.canReceive && !gate.canSend)
        gate.complete(.attached)
        #expect(gate.canReceive && gate.canSend)
        gate.close()
        #expect(!gate.canReceive && !gate.canSend)
    }

    @Test func silentPeerNeedsNoFirstPacketAndLateCallbacksStayClosed() {
        var gate = VoiceMediaGate()
        gate.complete(.attached)
        #expect(!gate.canReceive && !gate.canSend)
        gate.complete(.transport)
        #expect(gate.canSend)
        var cancelled = VoiceMediaGate()
        cancelled.complete(.transport)
        cancelled.close()
        cancelled.complete(.attached)
        cancelled.complete(.transport)
        #expect(!cancelled.canReceive && !cancelled.canSend)
    }
}
