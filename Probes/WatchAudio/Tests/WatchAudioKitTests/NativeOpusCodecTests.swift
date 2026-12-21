import Foundation
import Testing
@testable import WatchAudioKit

@Test func syntheticSignalRoundTrip() throws {
    let codec = try NativeOpusCodec()
    var packets = 0
    var samples = 0
    var energy = 0.0
    for frame in 0..<25 {
        let input = (0..<960).map { index in
            Float(0.2 * sin(2 * .pi * 440 * Double(frame * 960 + index) / 48_000))
        }
        for packet in try codec.encode(input) {
            #expect(packet.count <= 1275)
            let output = try codec.decode(packet)
            #expect(output.count <= 5760)
            packets += 1
            samples += output.count
            energy += output.reduce(0.0) { $0 + Double($1 * $1) }
        }
    }
    #expect(packets >= 20)
    #expect(samples >= 19_200)
    #expect(energy > 10)
}

/// Replay the two measured pre-start queue sizes. The remote timeline is
/// synthetic: the first tone arrives at +1 s. Run the 20 ms playback cadence
/// against a virtual clock so no actual audio, network or real sleep is needed.
@Test func startupBacklogPreservesFirstToneAndShortensSilence() throws {
    let codec = try NativeOpusCodec()
    let silence = [Float](repeating: 0, count: 960)
    let tone = (0..<960).map { Float(0.2 * sin(2 * .pi * 440 * Double($0) / 48_000)) }
    var quiet: [Data] = [], audible: [Data] = []
    for _ in 0..<240 { quiet += try codec.encode(silence) }
    for _ in 0..<10 { audible += try codec.encode(tone) }
    try #require(quiet.count >= 231 && audible.count >= 5)
    func replay(_ queued: Int, trim: Bool) throws -> (elapsed: Int, skipped: Int, first: Int) {
        let decoder = try NativeOpusCodec()
        let origin = ContinuousClock.now
        var jitter = OpusJitterBuffer(), filter = StartupSilenceFilter(), signal = AudioSignalCounter()
        for i in 0..<queued {
            jitter.insert(sequence: UInt16(i), payload: quiet[i], at: origin.advanced(by: .milliseconds((i - queued) * 20)))
        }
        var backlog = 0
        for tick in 0..<140 {
            let now = origin.advanced(by: .milliseconds(20 * tick))
            let packet = tick < 50 ? quiet[tick] : audible[(tick - 50) % audible.count]
            jitter.insert(sequence: UInt16(queued + tick), payload: packet, at: now)
            backlog = max(0, backlog - 960)
            for _ in 0..<12 where backlog < 5760 {
                guard let entry = jitter.popTimed(at: now) else { break }
                let samples = try decoder.decode(entry.payload)
                if trim && filter.skip(samples, received: entry.received, now: now) { continue }
                backlog += samples.count
                if signal.observe(samples) {
                    let age = origin.duration(to: entry.received).components.attoseconds / 1_000_000_000_000_000
                    let seconds = origin.duration(to: entry.received).components.seconds
                    return (tick * 20 + backlog / 48, filter.skippedFrames / 48, Int(seconds * 1000 + age))
                }
            }
        }
        throw WatchAudioError.invalidFrame
    }
    for depth in [231, 40] {
        let before = try replay(depth, trim: false), after = try replay(depth, trim: true)
        print("Synthetic startup packets=\(depth) old_ms=\(before.elapsed) new_ms=\(after.elapsed) skipped_ms=\(after.skipped) tone_arrival_ms=\(after.first)")
        #expect(before.first == after.first && after.first >= 1000)
        #expect(after.elapsed < before.elapsed && after.skipped > 0)
    }
}

@Test func invalidFramesRejectedBeforeConversion() throws {
    let codec = try NativeOpusCodec()
    #expect(throws: WatchAudioError.invalidFrame) { try codec.encode([]) }
    #expect(throws: WatchAudioError.invalidFrame) { try codec.encode(Array(repeating: Float.nan, count: 960)) }
    #expect(throws: WatchAudioError.invalidFrame) { try codec.encode(Array(repeating: 2, count: 960)) }
}

@Test func packetBoundsAndReset() throws {
    let codec = try NativeOpusCodec()
    #expect(throws: WatchAudioError.invalidPacket) { try codec.decode(Data()) }
    #expect(throws: WatchAudioError.invalidPacket) { try codec.decode(Data(repeating: 0, count: 1276)) }
    for _ in 0..<3 { _ = try codec.encode(Array(repeating: 0, count: 960)) }
    codec.reset()
    let packets = try codec.encode(Array(repeating: 0, count: 960))
    #expect(packets.allSatisfy { $0.count <= 1275 })
}

/// The test tone is entirely within the 211 packets v14 would have evicted.
@Test func delayedActivationPreservesOpeningWithoutEarlyPlayback() throws {
    let codec = try NativeOpusCodec(), start = ContinuousClock.now
    var old = OpusJitterBuffer(), active = OpusJitterBuffer(), held = VoiceOpeningBuffer()
    let tone = (0..<960).map { Float(0.15 * sin(2 * .pi * 400 * Double($0) / 48_000)) }
    let silence = [Float](repeating: 0, count: 960)
    var index = 0
    for frame in 0..<275 {
        for packet in try codec.encode((12..<32).contains(frame) ? tone : silence) where index < 261 {
            let now = start.advanced(by: .milliseconds(index * 20))
            old.insert(sequence: UInt16(index), payload: packet, at: now)
            active.insert(sequence: UInt16(index), payload: packet, at: now)
            while let entry = active.popTimed(at: now) {
                held.append(try codec.decode(entry.payload), received: entry.received, decoded: now, authorized: false, trim: true)
            }
            let forbidden = held.pop(authorized: false)
            #expect(forbidden == nil)
            index += 1
        }
    }
    #expect(index == 261 && old.overflowDrops == 211)
    #expect(active.overflowDrops == 0 && held.discardedFrames == 0)
    #expect(held.beforeSignal.signalFrames > 0)
    held.finishHolding()
    var output = AudioSignalCounter()
    while var block = held.pop(authorized: true) { output.observe(block.samples); block.erase() }
    #expect(output.signalFrames == held.beforeSignal.signalFrames)
}

@Test func pendingAudioIsBoundedAndClearedOnCancellation() {
    var held = VoiceOpeningBuffer()
    let at = ContinuousClock.now
    for _ in 0..<501 {
        held.append(Array(repeating: 0.2, count: 960), received: at, decoded: at, authorized: false, trim: true)
    }
    #expect(held.queuedFrames == 480_000 && held.discardedSignalFrames == 960)
    held.clear()
    let stale = held.pop(authorized: true)
    #expect(stale == nil && held.queuedFrames == 0)
    var quiet = VoiceOpeningBuffer()
    for _ in 0..<261 { quiet.append(Array(repeating: 0, count: 960), received: at, decoded: at, authorized: false, trim: true) }
    #expect(quiet.queuedFrames == 0 && quiet.beforeSignal.signalFrames == 0)
}

@Test func verifiesSentOpusIndependentlyAndStopsAtItsBudget() throws {
    let probe = OpusSendProbe(), source = try NativeOpusCodec()
    let tone = (0..<960).map { Float(0.2 * sin(2 * .pi * Double($0) / 48)) }
    for index in 0..<760 {
        if index == 5 { probe.resetDecoder() }
        for packet in try source.encode(tone) { probe.observeSent(packet) }
    }
    #expect(probe.report["checked_packets"] == 750 && probe.report["decode_errors"] == 0)
    #expect((probe.report["above_signal_frames"] ?? 0) > 0)
    let invalid = OpusSendProbe()
    for _ in 0..<10 { invalid.observeSent(Data()) }
    #expect(invalid.report["checked_packets"] == 3 && invalid.report["decode_errors"] == 3)
    #expect(invalid.report["frames"] == 0)
}

@Test func startupSilenceIsTwentyMillisecondsOfQuietAndNeverPlaysAsSpeech() throws {
    let decoder = try NativeOpusCodec()
    var leading = OpusLeadIn(), signal = AudioSignalCounter(), opening = VoiceOpeningBuffer()
    var frames = 0
    for _ in 0..<50 {
        let pcm = try decoder.decode(OpusLeadIn.silence)
        frames += pcm.count
        leading.observe(packet: OpusLeadIn.silence, decoded: pcm)
        signal.observe(pcm)
        opening.append(pcm, received: .now, decoded: .now, authorized: false, trim: true)
    }
    #expect((47_000...48_000).contains(frames))
    #expect(signal.signalFrames == 0 && opening.queuedFrames == 0)
    #expect(leading.report["opus_silence_packets"] == 50)
    #expect(leading.report["near_zero_frames"] == frames)
    let encoder = try NativeOpusCodec()
    let tone = (0..<960).map { Float(0.1 * sin(2 * .pi * Double($0) / 48)) }
    for _ in 0..<6 {
        for packet in try encoder.encode(tone) { signal.observe(try decoder.decode(packet)) }
    }
    #expect(signal.signalFrames > 0)
}
