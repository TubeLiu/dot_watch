import Testing
import DotCompanion

struct VoiceCallTimingTests {
    @Test func delayedSocketDoesNotHideTimeSpentWaitingForActivation() {
        let origin = ContinuousClock.now
        let tap = origin + .seconds(10)
        for (offset, waiting) in [(80, 400), (500, 0)] {
            var t = VoiceCallTiming(start: origin, preparing: true)
            t.mark("tap_call", at: tap)
            t.mark("callkit_performed", at: tap + .milliseconds(75))
            t.mark("callkit_did_activate", at: tap + .milliseconds(500))
            t.mark("udp_socket_start", at: tap + .milliseconds(offset))
            var trace = ["ready_ms": 800 - offset, "waiting_ms": waiting]
            if waiting > 0 {
                trace["first_wait_ms"] = 20
                trace["last_wait_exit_ms"] = 420
            }
            let values = t.udpTimings(trace)
            #expect(values["tap_to_udp_ready"] == 800)
            #expect(values["udp_ready_minus_activation"] == 300)
            #expect(values["socket_minus_activation"] == offset - 500)
            #expect(values["performed_to_socket"] == offset - 75)
            #expect(values["udp_waiting"] == waiting)
            #expect(values["udp_outside_waiting"] == 800 - offset - waiting)
            #expect(values["first_wait_minus_activation"] == (waiting > 0 ? -400 : nil))
            #expect(values["last_wait_exit_minus_activation"] == (waiting > 0 ? 0 : nil))
            t.mark("edge_ticket_replaced", at: tap + .seconds(1))
            #expect(t.udpTimings(trace).isEmpty)
        }
    }

    @Test func incompleteSocketDiagnosticsDoNotInventReadiness() {
        let start = ContinuousClock.now
        var t = VoiceCallTiming(start: start)
        #expect(t.udpTimings([:]).isEmpty)
        t.mark("udp_socket_start", at: start + .milliseconds(70))
        #expect(t.udpTimings(["waiting_ms": 5]) == ["tap_to_socket": 70])
    }

    @Test func identityOverlapExcludesPreTapWorkAndReplacedPeers() {
        let origin = ContinuousClock.now
        for (begin, finish, expected) in [(300, 2100, 900), (300, 900, 0), (1300, 1500, 200), (2150, 2400, 0)] {
            var timing = VoiceCallTiming(start: origin, preparing: true)
            timing.mark("tap_call", at: origin + .milliseconds(1000))
            timing.mark("dial_identity_start", at: origin + .milliseconds(begin))
            timing.mark("dial_identity_done", at: origin + .milliseconds(finish))
            timing.mark("edge_activate_start", at: origin + .milliseconds(1100))
            timing.mark("transport_ready", at: origin + .milliseconds(2000))
            #expect(timing.dialOverlapTimings["identity_and_transport"] == expected)
            timing.mark("edge_ticket_replaced", at: origin + .milliseconds(2001))
            #expect(timing.dialOverlapTimings["identity_and_transport"] == nil)
        }
    }

    @Test func overlappingAudioAndTransportUseOnlyTheirIntersection() {
        let now = ContinuousClock.now
        for (start, end, overlap) in [(200, 1200, 500), (350, 560, 210), (840, 1100, 0)] {
            var t = VoiceCallTiming(start: now)
            t.mark("callkit_start", at: now + .milliseconds(40))
            t.mark("callkit_performed", at: now + .milliseconds(180))
            t.mark("edge_activate_start", at: now + .milliseconds(start))
            #expect(t.dialOverlapTimings["audio_and_transport"] == nil)
            t.mark("transport_ready", at: now + .milliseconds(end))
            t.mark("audio_ready_muted", at: now + .milliseconds(700))
            t.mark("edge_bootstrap_sent", at: now + .milliseconds(1250))
            #expect(t.dialOverlapTimings["audio_and_transport"] == overlap)
            #expect(t.dialOverlapTimings["transport_to_bootstrap"] == 1250 - end)
            #expect(t.dialOverlapTimings["tap_to_performed"] == 180)
        }
    }

    @Test func stoppingIOIsSeparateFromEngineReleaseAndConfirmation() {
        let now = ContinuousClock.now
        var t = VoiceCallTiming(start: now)
        t.mark("tap_end", at: now)
        t.mark("local_io_silenced", at: now + .milliseconds(120))
        t.mark("system_end_start", at: now + .milliseconds(135))
        t.mark("engine_stop_start", at: now + .milliseconds(145))
        #expect(t.hangupTimings["local_io_silenced"] == 120)
        #expect(t.hangupTimings["local_audio_closed"] == nil)
        t.mark("engine_stopped", at: now + .milliseconds(670))
        t.mark("local_audio_closed", at: now + .milliseconds(695))
        #expect(t.hangupTimings["local_audio_closed"] == 695)
        #expect(t.hangupTimings["end_confirmed"] == nil)
    }

    @Test func earlierSessionCannotCountAsBidirectionalReadiness() {
        let origin = ContinuousClock.now
        var timing = VoiceCallTiming(start: origin)
        timing.mark("session_started_received", at: origin.advanced(by: .milliseconds(350)))
        timing.mark("transport_ready", at: origin.advanced(by: .milliseconds(600)))
        #expect(timing.readinessWindow.isEmpty)
        timing.mark("attach_done", at: origin.advanced(by: .milliseconds(1000)))
        #expect(timing.readinessWindow.isEmpty)
        timing.mark("voice_ready", at: origin.advanced(by: .milliseconds(1010)))
        #expect(timing.readinessWindow == ["session_before_attach_ms": 650, "both_before_attach_ms": 400])
        #expect(timing.elapsed("voice_ready", from: "tap_call") == 1010)
    }

    @Test func aManualRetryIncludesTheFirstTimeoutAndTheWaitForUserAction() {
        let origin = ContinuousClock.now
        var timing = VoiceCallTiming(start: origin)
        func step(_ key: String, _ milliseconds: Int) {
            timing.mark(key, at: origin.advanced(by: .milliseconds(milliseconds)))
        }
        step("voice_ready", 10_000)
        step("tap_end", 20_000)
        step("local_audio_closed", 20_040)
        step("system_end_confirmed", 20_250)
        step("server_stop_done", 30_000)
        #expect(timing.elapsed("end_confirmed", from: "tap_end") == nil)
        step("tap_end", 42_000)
        step("local_audio_closed", 42_005)
        step("system_end_confirmed", 42_015)
        step("server_stop_confirmed", 45_000)
        step("end_confirmed", 45_010)
        #expect(timing.elapsed("voice_ready", from: "tap_call") == 10_000)
        #expect(timing.elapsed("local_audio_closed", from: "tap_end") == 40)
        #expect(timing.elapsed("system_end_confirmed", from: "tap_end") == 250)
        #expect(timing.elapsed("end_confirmed", from: "tap_end") == 25_010)
        #expect(timing.elapsed("tap_end", from: "end_confirmed") == nil)
    }
}

@Test func activationTimingUsesTheSelectedTicketAndArrivalClock() {
    let start = ContinuousClock.now
    var t = VoiceCallTiming(start: start)
    t.mark("allocate_done", at: start + .milliseconds(3550))
    t.mark("edge_bootstrap_sent", at: start + .milliseconds(4440))
    #expect(t.activationWindow == ["ticket_to_bootstrap": 890])
    t.mark("session_started_received", at: start + .milliseconds(9472))
    t.mark("session_started_handled", at: start + .milliseconds(9480))
    t.mark("voice_ready", at: start + .milliseconds(9501))
    #expect(t.activationWindow == ["ticket_to_bootstrap": 890, "ticket_to_started": 5922,
                                  "bootstrap_to_started": 5032, "started_to_handled": 8, "handled_to_voice_ready": 21])
    var replaced = VoiceCallTiming(start: start, preparing: true)
    replaced.mark("allocate_done", at: start + .milliseconds(100))
    replaced.mark("edge_refresh_done", at: start + .milliseconds(5000))
    replaced.mark("edge_ticket_replaced", at: start + .milliseconds(5001))
    replaced.mark("edge_bootstrap_sent", at: start + .milliseconds(5100))
    #expect(replaced.activationWindow == ["ticket_to_bootstrap": 100])
}

@Test func replacementWhileWaitingResetsAgeOnlyForNewTicket() {
    let now = ContinuousClock.now
    for replaced in [true, false] {
        var timing = VoiceCallTiming(start: now, preparing: true)
        timing.mark("allocate_done", at: now + .seconds(1))
        timing.mark("waiting_refresh_done", at: now + .seconds(20))
        if replaced { timing.mark("waiting_replaced", at: now + .seconds(20)) }
        timing.mark("edge_bootstrap_sent", at: now + .seconds(23))
        #expect(timing.activationWindow["ticket_to_bootstrap"] == (replaced ? 3000 : 22000))
    }
}

@Test func immediateIdleStopRequiresJournaledUnusedTicketAndSettledRenewal() {
    var timing = VoiceCallTiming(preparing: true)
    #expect(!timing.canReleaseIdleTicket(allocating: false))
    timing.mark("edge_prepared")
    #expect(timing.canReleaseIdleTicket(allocating: false))
    #expect(!timing.canReleaseIdleTicket(allocating: true))
    timing.mark("waiting_refresh_start")
    #expect(!timing.canReleaseIdleTicket(allocating: false))
    timing.mark("waiting_refresh_done")
    #expect(timing.canReleaseIdleTicket(allocating: false))
    timing.mark("tap_call")
    #expect(!timing.canReleaseIdleTicket(allocating: false))
    #expect(!VoiceCallTiming().canReleaseIdleTicket(allocating: false))
}

@Test func holdHistoryKeepsLaterWakeWithoutOverwritingFirst() {
    let start = ContinuousClock.now
    var clock = VoiceCallTiming(start: start, preparing: true)
    clock.recordHold(from: start + .milliseconds(48), to: start + .milliseconds(572))
    clock.recordHold(from: start + .milliseconds(15006), to: start + .milliseconds(25041))
    #expect(clock.milestones["preparation_resumed"] == 572)
    #expect(clock.holds == [["start":48, "resume":572], ["start":15006, "resume":25041]])
    for index in 26...40 {
        clock.recordHold(from: start + .seconds(index), to: start + .seconds(index+1))
    }
    #expect(clock.holds.count == 8 && clock.holds.last?["resume"] == 41000)
}

@Test func hangupSeparatesLocalReleaseAndConfirmedStop() {
    let start = ContinuousClock.now
    var clock = VoiceCallTiming(start: start)
    clock.mark("tap_end", at: start + .seconds(5))
    clock.mark("capture_closed", at: start + .milliseconds(5001))
    clock.mark("local_audio_closed", at: start + .milliseconds(5748))
    clock.mark("server_stop_done", at: start + .milliseconds(11764))
    #expect(clock.hangupTimings == ["capture_closed":1, "local_audio_closed":748])
    clock.mark("server_stop_confirmed", at: start + .milliseconds(11764))
    #expect(clock.hangupTimings["waiting_after_audio"] == 6016)
    #expect(clock.hangupTimings["end_confirmed"] == nil)
    clock.mark("end_confirmed", at: start + .milliseconds(11770))
    #expect(clock.hangupTimings["end_confirmed"] == 6770)
}

@Test func silenceComparisonNeedsARealOpportunityAndSuccessfulDelivery() {
    let origin = ContinuousClock.now
    var timing = VoiceCallTiming(start: origin, preparing: true)
    func result(_ enabled: Bool, _ sent: Int) -> String {
        timing.silenceTrial(live: true, enabled: enabled, sent: sent)
    }
    #expect(result(false, 0) == "not_dialed")
    timing.mark("tap_call", at: origin + .seconds(8))
    #expect(result(false, 0) == "no_bootstrap")
    timing.mark("edge_bootstrap_sent", at: origin + .seconds(9))
    #expect(result(true, 2) == "not_connected")
    timing.mark("voice_ready", at: origin + .seconds(10))
    #expect(result(true, 0) == "no_window")
    #expect(result(false, 0) == "no_window")
    timing.mark("startup_silence_opportunity", at: origin + .milliseconds(9020))
    #expect(result(false, 0) == "disabled")
    #expect(result(true, 0) == "not_sent")
    #expect(result(false, 1) == "unexpected_send")
    #expect(result(true, 22) == "sent")
    timing.mark("startup_silence_failed")
    #expect(result(true, 22) == "send_failed")
}

@Test func openingTimeUsesTheActualTapAndDoesNotCountMissingPlaybackAsInstantaneous() {
    let now = ContinuousClock.now
    var timing = VoiceCallTiming(start: now, preparing: true)
    timing.mark("edge_prepared", at: now + .seconds(2))
    timing.mark("tap_call", at: now + .seconds(22))
    timing.mark("edge_bootstrap_sent", at: now + .seconds(24))
    timing.mark("first_startup_silence_sent", at: now + .milliseconds(24020))
    timing.mark("voice_ready", at: now + .milliseconds(24500))
    #expect(timing.openingTimings["dial_to_played"] == nil)
    timing.mark("first_signal_packet_received", at: now + .milliseconds(25600))
    timing.mark("first_playback_signal_completed", at: now + .milliseconds(25700))
    #expect(timing.openingTimings == ["prepared_to_dial": 20000, "dial_to_ready": 2500,
        "bootstrap_to_first_silence": 20, "dial_to_played": 3700, "ready_to_played": 1200,
        "ready_to_signal": 1100, "signal_to_played": 100])
}
