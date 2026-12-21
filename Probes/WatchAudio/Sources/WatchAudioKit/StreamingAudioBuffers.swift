import Foundation
import AVFAudio
import Synchronization

/// Count input or decoded blocks at roughly -46 dBFS RMS or more.
/// The threshold estimates signal presence and cannot identify speech.
public struct AudioSignalCounter: Sendable {
    public private(set) var signalFrames = 0
    public init() {}

    @discardableResult public mutating func observe(_ samples: [Float]) -> Bool {
        guard !samples.isEmpty else { return false }
        let power = samples.reduce(Float.zero) { $0 + $1 * $1 }
        guard power.isFinite, power >= Float(samples.count) * 0.000025 else { return false }
        signalFrames += samples.count
        return true
    }
}

/// Aggregate, bounded diagnostics only. Never retain audio or a time series.
/// Keep weak background energy distinct from digital zero and normal speech
/// levels. Neither peak nor RMS indicates that a human spoke.
public struct AudioPowerSummary: Sendable {
    public private(set) var frames = 0
    private var nonzero = 0
    private var maximum: Float = 0
    private var peakPower: Double = 0
    private var aboveQuiet = 0
    private var aboveSignal = 0
    public init() {}
    public mutating func observe(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        var power = 0.0, peak: Float = 0, count = 0
        for sample in samples {
            guard sample.isFinite else { return }
            let value = abs(sample)
            if value > 0 { count += 1 }
            peak = max(peak, value)
            power += Double(value) * Double(value)
        }
        power /= Double(samples.count)
        frames += samples.count; nonzero += count
        maximum = max(maximum, peak); peakPower = max(peakPower, power)
        if power >= 0.00000025 { aboveQuiet += samples.count }
        if power >= 0.000025 { aboveSignal += samples.count }
    }
    public enum Level: String, Sendable { case absent, zero, faint, quiet, signal }
    public var level: Level {
        if frames == 0 { return .absent }
        if nonzero == 0 { return .zero }
        if aboveSignal > 0 { return .signal }
        return aboveQuiet > 0 ? .quiet : .faint
    }
    public var report: [String: Int] {
        var data = ["frames": frames, "nonzero_frames": nonzero, "above_quiet_frames": aboveQuiet,
                    "above_signal_frames": aboveSignal]
        if maximum > 0 {
            data["peak_dbfs"] = Int(max(-120, 20 * log10(Double(maximum))).rounded())
            data["max_block_rms_dbfs"] = Int(max(-120, 10 * log10(peakPower)).rounded())
        }
        return data
    }
}

/// Evidence at each boundary. Playback completion is a system callback,
/// not proof of audibility. A low level alone cannot identify speech.
public enum VoiceOutputState: String, Sendable {
    case noPackets, emptyDecode, digitalZero, lowLevel, decodedOnly, scheduled, played

    public init(packets: Int, decoded: AudioPowerSummary.Level, earlySignal: Bool,
                scheduled: Bool, played: Bool) {
        if played { self = .played }
        else if scheduled { self = .scheduled }
        else if earlySignal || decoded == .signal { self = .decodedOnly }
        else if packets == 0 { self = .noPackets }
        else if decoded == .absent { self = .emptyDecode }
        else if decoded == .zero { self = .digitalZero }
        else { self = .lowLevel }
    }

    public func suggestSpeaking(muted: Bool, hasMicPacket: Bool, inputActivity: Bool) -> Bool {
        !muted && hasMicPacket && !inputActivity && (self == .digitalZero || self == .lowLevel)
    }
}

/// Verify only the first 15 s worth of outgoing 20 ms packets, using an
/// independent decoder. Never feed this audio to playback or back to the peer.
public final class OpusSendProbe {
    private var decoder: NativeOpusCodec?
    private var decoded = AudioPowerSummary()
    private var attempted = 0, failures = 0
    public init() {}
    public func observeSent(_ packet: Data) {
        guard attempted < 750, failures < 3 else { return }
        attempted += 1
        do {
            if decoder == nil { decoder = try NativeOpusCodec() }
            guard let decoder else { return }
            var samples = try decoder.decode(packet)
            defer { samples.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) } }
            decoded.observe(samples)
        } catch { failures += 1; resetDecoder() }
        if attempted == 750 { resetDecoder() }
    }
    public func resetDecoder() { decoder?.reset(); decoder = nil }
    public var report: [String: Int] {
        var data = decoded.report
        data["checked_packets"] = attempted; data["decode_errors"] = failures
        return data
    }
}

/// At most 500 ms of microphone audio (the tap delivers ~100 ms bursts and the
/// reader can be late). Overflow drops old speech; mute and
/// close discard everything and reject callbacks admitted before teardown.
public final class StreamingCaptureBuffer: Sendable {
    private struct State: Sendable { var samples: [Float] = []; var closed = false; var muted = true; var invalid = false; var dropped = 0 }
    private let state = Mutex(State())
    public let sampleRate: Double
    private let limit: Int
    public init(sampleRate: Double) throws {
        guard sampleRate.isFinite, (8_000...96_000).contains(sampleRate) else { throw WatchAudioError.invalidFrame }
        self.sampleRate = sampleRate; limit = Int(sampleRate * 0.5)
    }
    public var invalidInput: Bool { state.withLock { $0.invalid } }
    public var droppedFrames: Int { state.withLock { $0.dropped } }
    public func append(_ input: AVAudioPCMBuffer) {
        state.withLock { value in
            guard !value.closed, !value.muted else { return }
            guard input.frameLength <= 8192, input.format.sampleRate == sampleRate,
                  input.format.commonFormat == .pcmFormatFloat32, !input.format.isInterleaved,
                  (1...2).contains(input.format.channelCount), let channels = input.floatChannelData else { value.invalid = true; return }
            let length = Int(input.frameLength)
            let excess = max(0, value.samples.count + length - limit)
            if excess > 0 {
                value.dropped += excess
                value.samples.removeFirst(min(excess, value.samples.count))
            }
            for index in max(0, length - limit)..<length {
                let sample = input.format.channelCount == 1 ? channels[0][index] : (channels[0][index] + channels[1][index]) * 0.5
                guard sample.isFinite else { value.invalid = true; return }
                value.samples.append(min(1, max(-1, sample)))
            }
        }
    }
    public func drain() -> [Float] {
        state.withLock { value in
            let samples = value.samples; value.samples = []; return samples
        }
    }
    public func setMuted(_ muted: Bool) {
        state.withLock { value in
            value.muted = muted
            value.samples.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
            value.samples.removeAll()
        }
    }
    public func close() {
        state.withLock { value in
            value.closed = true; value.muted = true
            value.samples.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }; value.samples.removeAll()
        }
    }
    public nonisolated static func tap(into capture: StreamingCaptureBuffer) -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        { @Sendable buffer, _ in capture.append(buffer) }
    }
}

/// Bounded sequence-aware receive queue. Startup and missing-packet waits use
/// elapsed time, so rapid decoder calls cannot mistake reordering for loss.
/// Serial use required. All payloads are already authenticated by the transport.
public struct OpusJitterBuffer {
    public struct Entry: Sendable {
        public let payload: Data
        public let received: ContinuousClock.Instant
    }
    private var packets: [UInt16: Entry] = [:]
    private var next: UInt16?
    private var playing = false
    private var startedAt: ContinuousClock.Instant?
    private var lastArrival: ContinuousClock.Instant?
    private var missingSince: ContinuousClock.Instant?
    public private(set) var lostPackets = 0
    public private(set) var latePackets = 0
    public private(set) var duplicatePackets = 0
    public private(set) var overflowDrops = 0
    /// Hasta 1 s de paquetes de 20 ms: una red móvil los entrega a ráfagas.
    public static let capacity = 50
    public init() {}
    public mutating func insert(sequence: UInt16, payload: Data, at now: ContinuousClock.Instant = .now) {
        guard !payload.isEmpty, payload.count <= NativeOpusCodec.maximumPacketBytes else { return }
        if packets[sequence] != nil { duplicatePackets += 1; return }
        if packets.isEmpty, let lastArrival, lastArrival.duration(to: now) >= .milliseconds(120) {
            playing = false; startedAt = now; missingSince = nil
        }
        if let next {
            let distance = Int16(bitPattern: sequence &- next)
            if distance < 0 {
                if playing || distance < -64 { latePackets += 1; return }
                self.next = sequence
            } else if distance > 64 { overflowDrops += packets.count; reset(); self.next = sequence }
        } else { next = sequence }
        if packets.count >= Self.capacity, let next,
           let oldest = packets.keys.min(by: { $0 &- next < $1 &- next }) {
            packets.removeValue(forKey: oldest)
            self.next = oldest &+ 1; overflowDrops += 1
        }
        if startedAt == nil { startedAt = now }
        lastArrival = now
        packets[sequence] = Entry(payload: payload, received: now)
    }
    public mutating func pop(at now: ContinuousClock.Instant = .now) -> Data? {
        popTimed(at: now)?.payload
    }
    public mutating func popTimed(at now: ContinuousClock.Instant = .now) -> Entry? {
        guard let sequence = next else { return nil }
        if !playing {
            guard startedAt.map({ $0.duration(to: now) >= .milliseconds(120) }) == true else { return nil }
            playing = true
        }
        if let packet = packets.removeValue(forKey: sequence) {
            next = sequence &+ 1; missingSince = nil; return packet
        }
        guard !packets.isEmpty else { missingSince = nil; return nil }
        if let missingSince, missingSince.duration(to: now) >= .milliseconds(60),
           let available = packets.keys.min(by: { $0 &- sequence < $1 &- sequence }) {
            // A burst loss needs one reorder wait, not one wait per lost packet.
            next = available; self.missingSince = nil; lostPackets += Int(available &- sequence)
        } else if missingSince == nil { missingSince = now }
        return nil
    }
    public mutating func reset() { packets.removeAll(); next = nil; playing = false; startedAt = nil; lastArrival = nil; missingSince = nil }
    public var count: Int { packets.count }
}

/// A fixed Opus 20 ms silence frame. Count exact matches separately from
/// other small packets and decoded near-zero samples. Never retain payloads.
public struct OpusLeadIn: Sendable {
    public static let silence = Data([0xf8, 0xff, 0xfe])
    private var leading = true
    private var exact = 0, otherSmall = 0, larger = 0, empty = 0, frames = 0
    public init() {}
    public mutating func observe(packet: Data, decoded: [Float]) {
        guard leading else { return }
        guard !decoded.isEmpty else { empty += 1; return }
        guard StartupSilenceFilter.isNearZero(decoded) else { leading = false; return }
        frames += decoded.count
        if packet == Self.silence { exact += 1 }
        else if packet.count <= 3 { otherSmall += 1 }
        else { larger += 1 }
    }
    public var report: [String: Int] {
        ["opus_silence_packets": exact, "other_small_packets": otherSmall,
         "larger_quiet_packets": larger, "empty_decodes": empty, "near_zero_frames": frames]
    }
}

/// Discard only stale, near-zero lead-in after the session gate opens. A
/// single non-quiet sample permanently disables trimming for this call.
public struct StartupSilenceFilter: Sendable {
    public private(set) var skippedFrames = 0
    private var leading = true
    public init() {}

    static func isNearZero(_ samples: [Float]) -> Bool { samples.allSatisfy { abs($0) < 0.0005 } }

    public mutating func skip(_ samples: [Float], received: ContinuousClock.Instant,
                              now: ContinuousClock.Instant = .now, holding: Bool = false) -> Bool {
        guard leading, !samples.isEmpty else { return false }
        guard Self.isNearZero(samples) else { leading = false; return false }
        guard holding || received.duration(to: now) >= .milliseconds(180) else { return false }
        skippedFrames += samples.count
        return true
    }
}

/// Drain ordered packets while activation is pending. Keep the opening words
/// out of the 50-packet jitter buffer until the owner authorizes playback.
public struct VoiceOpeningBuffer {
    public struct Block {
        public var samples: [Float]
        public let received, decoded: ContinuousClock.Instant
        public mutating func erase() {
            samples.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
            samples.removeAll()
        }
    }
    // Bound by the 10 s activation deadline, 1.92 MB of mono 48 kHz PCM.
    private static let capacity = 480_000
    private var blocks: [Block?] = []
    private var head = 0
    public private(set) var queuedFrames = 0
    public private(set) var discardedFrames = 0
    public private(set) var discardedSignalFrames = 0
    public private(set) var beforeFrames = 0
    public private(set) var trimmedTailFrames = 0
    public private(set) var silentAfterEnableFrames = 0
    private var quietTailBlocks = 0
    public private(set) var beforeSignal = AudioSignalCounter()
    public private(set) var leadingSilence = StartupSilenceFilter()
    public private(set) var firstEarlySignal: ContinuousClock.Instant?
    public init() {}

    public mutating func append(_ samples: consuming [Float], received: ContinuousClock.Instant,
                                decoded: ContinuousClock.Instant, authorized: Bool, trim: Bool) {
        guard !samples.isEmpty else { return }
        var block = Block(samples: samples, received: received, decoded: decoded)
        if !authorized {
            beforeFrames += block.samples.count
            if beforeSignal.observe(block.samples), firstEarlySignal == nil { firstEarlySignal = received }
        }
        // Keep the player running but leave the queue empty until the first
        // non-quiet sample. After that sample all pauses are preserved.
        if trim && leadingSilence.skip(block.samples, received: received, now: decoded, holding: true) {
            if authorized { silentAfterEnableFrames += block.samples.count }
            block.erase(); return
        }
        guard queuedFrames + block.samples.count <= Self.capacity else {
            var dropped = AudioSignalCounter()
            if dropped.observe(block.samples) { discardedSignalFrames += block.samples.count }
            discardedFrames += block.samples.count
            block.erase(); return
        }
        if !authorized {
            quietTailBlocks = block.samples.allSatisfy { abs($0) < 0.0005 } ? quietTailBlocks + 1 : 0
        }
        queuedFrames += block.samples.count
        blocks.append(block)
    }

    /// A greeting can be followed by seconds of silence while the server
    /// finishes starting. Keep pauses *within* speech and a short quiet tail.
    public mutating func finishHolding() {
        defer { quietTailBlocks = 0 }
        guard quietTailBlocks > 0, head == 0 else { return }
        let firstQuiet = blocks.count - quietTailBlocks
        var keep = firstQuiet, retained = 0
        while keep < blocks.count, retained < 5_760 {
            retained += blocks[keep]?.samples.count ?? 0
            keep += 1
        }
        while blocks.count > keep {
            let last = blocks.count - 1
            let count = blocks[last]?.samples.count ?? 0
            trimmedTailFrames += count; queuedFrames -= count
            blocks[last]?.erase(); blocks.removeLast()
        }
    }

    public mutating func pop(authorized: Bool) -> Block? {
        guard authorized, head < blocks.count, let block = blocks[head] else { return nil }
        queuedFrames -= block.samples.count
        blocks[head] = nil; head += 1
        if head == blocks.count || head >= 256 { blocks.removeFirst(head); head = 0 }
        return block
    }

    public mutating func clear() {
        for index in head..<blocks.count { blocks[index]?.erase() }
        blocks.removeAll(); queuedFrames = 0; head = 0; quietTailBlocks = 0
    }
}

/// A delayed audio cycle drains several real captured frames, without replacing
/// missing speech with generated audio or retaining an unbounded backlog.
/// El micrófono entrega ráfagas de ~100 ms: con el tope anterior (120 ms y
/// 3 tramas por ciclo) se perdía un 10 % de la voz en todas las llamadas.
public struct StreamingPCMFramer {
    private var samples: [Float] = []
    public private(set) var droppedFrames = 0
    /// 600 ms a 48 kHz.
    public static let capacity = 28_800
    public static let framesPerCycle = 8
    public init() {}
    public mutating func append(_ input: [Float]) {
        samples.append(contentsOf: input)
        let excess = max(0, samples.count - Self.capacity)
        if excess > 0 { samples.removeFirst(excess); droppedFrames += excess }
    }
    public mutating func takeFrames(limit: Int = StreamingPCMFramer.framesPerCycle) -> [[Float]] {
        let count = min(max(0, min(limit, Self.framesPerCycle)), samples.count / NativeOpusCodec.frameCount)
        let result = (0..<count).map { n in
            Array(samples[(n * NativeOpusCodec.frameCount)..<((n + 1) * NativeOpusCodec.frameCount)])
        }
        samples.removeFirst(count * NativeOpusCodec.frameCount)
        return result
    }
    public mutating func clear() {
        samples.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }; samples.removeAll()
    }
}

/// Completion callbacks update the count immediately on the audio callback
/// queue. A late callback from an interrupted player cannot debit a new queue.
public final class PlaybackFrameCounter: Sendable {
    private struct State: Sendable { var generation: UInt64 = 0; var frames = 0 }
    private let state = Mutex(State())
    public init() {}
    public var frames: Int { state.withLock { $0.frames } }
    public func enqueue(_ frames: Int) -> UInt64 {
        state.withLock { value in value.frames += max(0, frames); return value.generation }
    }
    public func complete(_ frames: Int, generation: UInt64) {
        state.withLock { value in
            guard generation == value.generation else { return }
            value.frames = max(0, value.frames - max(0, frames))
        }
    }
    public func clear() { state.withLock { $0.generation &+= 1; $0.frames = 0 } }
}
