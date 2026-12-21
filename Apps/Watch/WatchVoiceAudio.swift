#if PERSONAL_DIAGNOSTICS
import AVFAudio
import SwiftUI
import WatchAudioKit

/// User-started live audio. MainActor serializes converters and playback;
/// the actual microphone callback only copies into its Sendable bounded buffer.
@MainActor final class WatchVoiceAudio {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var capture: StreamingCaptureBuffer?
    private var codec: NativeOpusCodec?
    private var resampler: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var inputFrames = StreamingPCMFramer()
    private var leveler = PlaybackLeveler()
    private var heldBuffers: [UUID: AVAudioPCMBuffer] = [:]
    private let playbackFrames = PlaybackFrameCounter()
    private var tapInstalled = false
    private var sessionActive = false
    /// La sesión de audio la activa y desactiva CallKit, no esta clase.
    private var systemSession = false
    private var activating = false
    private var started = false
    private var muted = true
    private(set) var capturedFrames = 0
    private(set) var playedFrames = 0
    private(set) var resampledFrames = 0
    private(set) var encodedFrames = 0
    private(set) var emptyPlaybackRefills = 0
    private(set) var micSignal = AudioSignalCounter()
    private var rawInput = AudioPowerSummary()
    private var convertedInput = AudioPowerSummary()
    private var encoderInput = AudioPowerSummary()
    private var incoming = AudioPowerSummary()
    private(set) var startupLeadIn = OpusLeadIn()
    private(set) var connectedLeadIn = OpusLeadIn()
    private var scheduled = AudioPowerSummary()
    private let sentProbe = OpusSendProbe()
    private var incomingPackets = 0, incomingBytes = 0, tinyPackets = 0, blankDecodes = 0
    var audioLevels: [String: [String: Int]] {
        var remote = incoming.report
        remote["packets"] = incomingPackets; remote["payload_bytes"] = incomingBytes
        remote["packets_up_to_3_bytes"] = tinyPackets; remote["empty_decodes"] = blankDecodes
        return ["captured": rawInput.report, "resampled": convertedInput.report,
                "encoder_input": encoderInput.report, "sent_opus_check": sentProbe.report,
                "received_after_ready": remote, "scheduled": scheduled.report]
    }
    var outputState: VoiceOutputState {
        VoiceOutputState(packets: incomingPackets, decoded: incoming.level,
                         earlySignal: opening.beforeSignal.signalFrames > 0,
                         scheduled: firstSignalScheduled != nil, played: firstSignalPlayed != nil)
    }
    func checkSent(_ packet: Data) {
        if started && !muted { sentProbe.observeSent(packet) }
    }
    private(set) var playbackSignal = AudioSignalCounter()
    private(set) var opening = VoiceOpeningBuffer()
    private(set) var firstSignalReceived: ContinuousClock.Instant?
    private(set) var firstSignalDecoded: ContinuousClock.Instant?
    private(set) var firstSignalScheduled: ContinuousClock.Instant?
    private(set) var firstSignalQueueFrames: Int?
    private(set) var firstSignalPlayed: ContinuousClock.Instant?
    private(set) var droppedPlaybackFrames = 0
    private(set) var level = 0.0
    var queuedPlaybackFrames: Int { playbackFrames.frames }
    var captureSampleRate: Double { inputFormat?.sampleRate ?? 0 }
    var droppedCaptureFrames: Int { capture?.droppedFrames ?? finalDroppedCaptureFrames }
    var droppedResampledFrames: Int { inputFrames.droppedFrames }
    private var finalDroppedCaptureFrames = 0
    var fullyClosed: Bool { !sessionActive && !activating && engine == nil }

    private(set) var startupSteps: [String] = []
    var onStartupStep: (() -> Void)?
    var onFirstPlayback: ((ContinuousClock.Instant) -> Void)?

    private func markStartup(_ step: String) {
        startupSteps.append(step)
        onStartupStep?()
    }

    /// `systemSession`: CallKit ya configuró y activó la sesión de audio de la llamada.
    func prepare(systemSession: Bool = false) async throws {
        markStartup("microphone_permission")
        guard await AVAudioApplication.requestRecordPermission() else { throw WatchVoiceFailure.permission }
        try Task.checkCancellation()
        if systemSession {
            markStartup("callkit_session")
            self.systemSession = true
            sessionActive = true
        } else {
            let session = AVAudioSession.sharedInstance()
            markStartup("session_category")
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [])
            activating = true
            defer { activating = false }
            markStartup("session_activate")
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                session.activate(options: []) { @Sendable active, _ in
                    if active { continuation.resume() }
                    else { continuation.resume(throwing: WatchVoiceFailure.audio) }
                }
            }
            sessionActive = true
        }
        try Task.checkCancellation()
        markStartup("codec_init")
        let codec = try NativeOpusCodec()
        self.codec = codec
        let engine = AVAudioEngine()
        self.engine = engine
        markStartup("voice_processing_disable")
        try engine.inputNode.setVoiceProcessingEnabled(false)
        guard !engine.inputNode.isVoiceProcessingEnabled else { throw WatchVoiceFailure.audio }
        markStartup("voice_processing_disabled")
        markStartup("capture_format")
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard (1...2).contains(format.channelCount), format.commonFormat == .pcmFormatFloat32,
              !format.isInterleaved,
              let mono = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1),
              let resampler = AVAudioConverter(from: mono, to: codec.pcmFormat) else { throw WatchVoiceFailure.audio }
        inputFormat = mono
        self.resampler = resampler
        resampler.primeMethod = .none
        let capture = try StreamingCaptureBuffer(sampleRate: format.sampleRate)
        capture.setMuted(true)
        self.capture = capture
        markStartup("input_tap_install")
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format,
                                   block: StreamingCaptureBuffer.tap(into: capture))
        tapInstalled = true
        markStartup("player_connect")
        let player = AVAudioPlayerNode()
        self.player = player
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: codec.pcmFormat)
        markStartup("engine_prepare")
        engine.prepare()
    }

    // Mantiene el arranque previo a la conexión y la captura silenciada.
    // El reproductor solo recibe muestras cuando llega audio de la llamada.
    func startMuted() throws {
        guard let engine, let player, sessionActive else { throw WatchVoiceFailure.audio }
        setMuted(true)
        markStartup("engine_start")
        try engine.start()
        started = true
        markStartup("engine_started")
        markStartup("player_start")
        player.play()
        markStartup("player_started")
    }

    func enable(muted: Bool) throws {
        guard started, sessionActive else { throw WatchVoiceFailure.audio }
        setMuted(muted)
        opening.finishHolding()
        markStartup("call_audio_enabled")
    }

    func setMuted(_ muted: Bool) {
        self.muted = muted
        capture?.setMuted(muted)
        clearInput()
        resampler?.reset()
        codec?.resetEncoder()
        sentProbe.resetDecoder()
    }

    /// Drain up to 160 ms of fresh speech per tick (the tap delivers ~100 ms at once). The microphone
    /// clock determines available frames; a UI scheduling delay cannot slow it.
    func outgoing() throws -> [Data] {
        guard started, let codec else { return [] }
        // Keep RTP time and server turn detection running while muted. These
        // packets contain generated silence, never a retained microphone sample.
        if muted { return try codec.encode(Array(repeating: 0, count: NativeOpusCodec.frameCount)) }
        guard let capture, let resampler, let inputFormat else { return [] }
        guard !capture.invalidInput else { throw WatchVoiceFailure.audio }
        var samples = capture.drain()
        defer { samples.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }; samples.removeAll() }
        rawInput.observe(samples)
        capturedFrames += samples.count
        if !samples.isEmpty {
            guard let source = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
                  let input = source.floatChannelData?[0],
                  let output = AVAudioPCMBuffer(pcmFormat: codec.pcmFormat, frameCapacity: 8_192) else { throw WatchVoiceFailure.audio }
            source.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { input.update(from: $0.baseAddress!, count: $0.count) }
            defer { input.update(repeating: 0, count: samples.count); output.floatChannelData?[0].update(repeating: 0, count: Int(output.frameLength)) }
            var supplied = false
            var failure: NSError?
            let status = resampler.convert(to: output, error: &failure) { _, state in
                guard !supplied else { state.pointee = .noDataNow; return nil }
                supplied = true; state.pointee = .haveData; return source
            }
            guard status != .error, failure == nil, let channel = output.floatChannelData?[0] else { throw WatchVoiceFailure.audio }
            resampledFrames += Int(output.frameLength)
            var converted = Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
            convertedInput.observe(converted)
            inputFrames.append(converted)
            converted.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
        }
        var packets: [Data] = []
        var frames = inputFrames.takeFrames()
        defer { for index in frames.indices { frames[index].withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) } } }
        for frame in frames {
            encoderInput.observe(frame)
            packets += try codec.encode(frame)
            micSignal.observe(frame)
            encodedFrames += frame.count
        }
        return packets
    }

    func interruptPlayback() {
        opening.clear()
        player?.stop()
        for buffer in heldBuffers.values { buffer.floatChannelData?[0].update(repeating: 0, count: Int(buffer.frameLength)) }
        heldBuffers.removeAll(); playbackFrames.clear(); level = 0; leveler.reset()
        if started { player?.play() }
    }

    func decodeIncoming(_ packet: Data, received: ContinuousClock.Instant, edge: Bool, authorized: Bool) throws {
        guard started, let codec else { return }
        let samples = try codec.decode(packet)
        let decodedAt = ContinuousClock.now
        if authorized {
            connectedLeadIn.observe(packet: packet, decoded: samples)
            incomingPackets += 1; incomingBytes += packet.count
            if packet.count <= 3 { tinyPackets += 1 }
            if samples.isEmpty { blankDecodes += 1 }
            incoming.observe(samples)
        } else {
            startupLeadIn.observe(packet: packet, decoded: samples)
        }
        opening.append(samples, received: received, decoded: decodedAt, authorized: authorized, trim: edge)
    }

    func scheduleNext(authorized: Bool) throws {
        guard started, let codec, let player, var block = opening.pop(authorized: authorized) else { return }
        defer { block.erase() }
        try schedule(block.samples, received: block.received, decodedAt: block.decoded, codec: codec, player: player)
    }

    private func schedule(_ samples: [Float], received: ContinuousClock.Instant, decodedAt: ContinuousClock.Instant,
                          codec: NativeOpusCodec, player: AVAudioPlayerNode) throws {
        // Bound latency to 240 ms; discard received audio rather than growing
        // an unbounded scheduled queue after suspension or a delayed callback.
        guard playbackFrames.frames + samples.count <= 11_520 else {
            droppedPlaybackFrames += samples.count
            return
        }
        scheduled.observe(samples)
        let hasSignal = playbackSignal.observe(samples)
        guard let output = AVAudioPCMBuffer(pcmFormat: codec.pcmFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = output.floatChannelData?[0] else { throw WatchVoiceFailure.audio }
        output.frameLength = AVAudioFrameCount(samples.count)
        // El altavoz del reloj se queda corto: quita graves inútiles y comprime la voz
        // de Dot (hasta ×6 en lo bajo, sin recortar los picos). Ver PlaybackLeveler.
        samples.withUnsafeBufferPointer { source in
            for index in source.indices { channel[index] = leveler.process(source[index]) }
        }
        let id = UUID(), frames = samples.count
        if playbackFrames.frames == 0, playedFrames > 0 { emptyPlaybackRefills += 1 }
        heldBuffers[id] = output
        let counter = playbackFrames
        if hasSignal, firstSignalScheduled == nil {
            firstSignalReceived = received
            firstSignalDecoded = decodedAt
            firstSignalQueueFrames = counter.frames
            firstSignalScheduled = .now
        }
        let generation = counter.enqueue(frames)
        playedFrames += frames
        level = min(1, Double(samples.map(abs).max() ?? 0) * 3)
        player.scheduleBuffer(output, completionCallbackType: .dataPlayedBack) { @Sendable [weak self] _ in
            let completed = ContinuousClock.now
            counter.complete(frames, generation: generation)
            Task { @MainActor in
                guard let self, let buffer = self.heldBuffers.removeValue(forKey: id) else { return }
                buffer.floatChannelData?[0].update(repeating: 0, count: frames)
                if hasSignal, self.firstSignalPlayed == nil { self.firstSignalPlayed = completed }
                self.onFirstPlayback?(completed); self.onFirstPlayback = nil
                if self.playbackFrames.frames == 0 { self.level = 0 }
            }
        }
    }

    /// Prevent callbacks from contributing samples before tearing down the graph.
    /// The app and audio callbacks use the same closed capture buffer.
    @discardableResult func close(onCaptureClosed: () -> Void = {},
                                  onStep: (String) -> Void = { _ in }) -> Bool {
        stopIO(onCaptureClosed: onCaptureClosed, onStep: onStep)
        return releaseEngine(onStep: onStep)
    }

    /// Synchronous privacy boundary. Once this returns there is no input
    /// tap or playing node. The engine is still owned until releaseEngine.
    func stopIO(onCaptureClosed: () -> Void, onStep: (String) -> Void) {
        finalDroppedCaptureFrames = capture?.droppedFrames ?? finalDroppedCaptureFrames
        capture?.close(); capture = nil
        opening.clear()
        onStep("capture_closed")
        onCaptureClosed()
        // Remove the input tap before stopping either node, as in build 7.
        // Capture can no longer supply samples, but queued playback may remain.
        onStep("tap_remove_start")
        if tapInstalled { engine?.inputNode.removeTap(onBus: 0); tapInstalled = false }
        onStep("tap_removed")
        onStep("player_stop_start")
        player?.stop()
        onStep("local_io_silenced")
        player?.reset(); player = nil
        onStep("player_released")
        started = false
    }

    func releaseEngine(onStep: (String) -> Void) -> Bool {
        onStep("engine_stop_start")
        engine?.stop()
        onStep("engine_stopped")
        engine?.reset(); engine = nil
        onStep("graph_released")
        for buffer in heldBuffers.values { buffer.floatChannelData?[0].update(repeating: 0, count: Int(buffer.frameLength)) }
        heldBuffers.removeAll(); playbackFrames.clear(); level = 0; started = false; leveler.reset()
        sentProbe.resetDecoder()
        clearInput(); codec?.reset(); codec = nil; resampler = nil
        if sessionActive && systemSession {
            // CallKit desactiva la sesión al terminar la llamada del sistema.
            sessionActive = false; systemSession = false
        } else if sessionActive {
            do { try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation); sessionActive = false }
            catch { /* Retry End; never acknowledge a still-active audio session. */ }
        }
        return fullyClosed
    }
    private func clearInput() {
        inputFrames.clear()
    }
}

enum WatchVoiceFailure: String, Error { case permission, audio, noPairing, phone, transport, lease, stopped, callkit }
#endif
