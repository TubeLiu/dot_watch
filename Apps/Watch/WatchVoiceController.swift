#if PERSONAL_DIAGNOSTICS
import SwiftUI
import AVFAudio
import Synchronization
import DotCompanion
import DotCore
import DirectWatchLink
import WatchAudioKit
@preconcurrency import CallKit

/// Networking callbacks only touch this bounded, thread-safe inbox. No UI
/// actor, transcript, SDK audio buffer, or account credential crosses a callback.
private final class WatchVoiceInbox: Sendable {
    private struct State: Sendable {
        var closed = false
        var packets: [WatchOpusPacket] = []
        var events: [Data] = []
        var droppedPackets = 0
    }
    private let state = Mutex(State())
    func audio(_ packet: WatchOpusPacket) {
        state.withLock { value in
            guard !value.closed else { return }
            // 2 s de paquetes de 20 ms: con 32 se tiraba voz de Dot cuando la red la entregaba a ráfagas.
            if value.packets.count >= 100 { value.packets.removeFirst(); value.droppedPackets += 1 }
            value.packets.append(packet)
        }
    }
    func event(_ data: Data) {
        state.withLock { value in
            guard !value.closed, data.count <= 64 * 1024 else { return }
            if value.events.count >= 8 { value.events.removeFirst() }
            value.events.append(data)
        }
    }
    func drain() -> ([WatchOpusPacket], [Data]) {
        state.withLock { value in
            let result = (value.packets, value.events)
            value.packets.removeAll(); value.events.removeAll()
            return result
        }
    }
    func close() { state.withLock { $0.closed = true; $0.packets.removeAll(); $0.events.removeAll() } }
    var droppedPackets: Int { state.withLock { $0.droppedPackets } }
}

@MainActor final class WatchVoiceController: ObservableObject {
    @Published private(set) var message = "可以呼叫了"
    @Published private(set) var busy = false
    @Published private(set) var active = false
    @Published private(set) var cleaningUp = false
    @Published private(set) var timingSummary: String? = nil
    @Published private(set) var muted = false
    @Published private(set) var level = 0.0
    private var sessionID: UUID?
    private var lastClosedID: UUID?
    private var pairing: CharacterPairing?
    private var operation: Task<Void, Never>?
    private var cleanup: Task<Void, Never>?
    private var stream: Task<Void, Never>?
    private var transportTask: Task<Void, Error>?
    private var api: DotVoiceAPI?
    private var apiCredentialHash: String?
    // Do not cancel an allocation while its call ID is still unknown.
    private var allocating = false
    private var latencyStart = ContinuousClock.now
    private var latency: [String: Int] = [:]
    private static let stopDeadline: Duration = .seconds(5)
    private var audio = WatchVoiceAudio()
    private let callKit = WatchCallKit()
    private var link: DirectWatchLink?
    private var transportDiagnostics: [String: Any] = [:]
    private var inbox: WatchVoiceInbox?
    private var stopped = false
    private var connected = false
    private var phase = "idle"
    private var stoppedAt = "idle"
    private var failure: String?
    /// Resultado de cada intento de cerrar la llamada en el servidor ("ok" o un código).
    private var releaseAttempts: [String] = []
    private var credentialsStored = false
    private var receivedPackets = 0
    private var sentPackets = 0
    private var eventCount = 0
    private var inputEvents = 0
    private var outputEvents = 0
    /// Conversación de esta llamada: se guarda solo en el reloj (pantalla Conversaciones).
    private var transcript = DotTranscriptCollector()
    private var conversationID = UUID()
    private var conversationStart = Date()
    private var transcriptDirty = false
    private var transcriptSavedAt = Date.distantPast
    /// Tipos de evento recibidos, solo el nombre y el recuento, para el diagnóstico.
    private var eventTypes: [String: Int] = [:]
    private var mutePending = false
    private var jitterLostPackets = 0
    private var jitterLatePackets = 0
    private var jitterDuplicatePackets = 0
    private var jitterOverflowDrops = 0
    private var inboxDrops = 0
    private var lateAudioTicks = 0
    private var observers: [NSObjectProtocol] = []
    var canSyncSignIn: Bool { !active && (!busy || (stopped && operation == nil && cleanup == nil && audio.fullyClosed && callKit.released)) }

    func updateCredentialPresence(_ stored: Bool) { credentialsStored = stored }

    init() {
        callKit.onSystemEnd = { [weak self] in self?.end(reason: "user") }
        callKit.onSystemMute = { [weak self] value in self?.applyMute(value) }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { @Sendable [weak self] note in
            let began = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue
            if began { Task { @MainActor in self?.end(reason: "interruption") } }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { @Sendable [weak self] note in
            let removed = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            if removed { Task { @MainActor in self?.end(reason: "output_removed") } }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { @Sendable [weak self] _ in
            Task { @MainActor in self?.end(reason: "media_reset") }
        })
    }

    func start(pairing: CharacterPairing?) {
        guard !busy else { return }
        let tappedAt = ContinuousClock.now
        guard let pairing, pairing.appearance != nil else { message = "请在 iPhone 上刷新 Dot。"; return }
        let credentials: ChatGPTCredentials
        let pendingRelease: Bool
        do {
            guard let record = try PrivateWatchKeychain.record(), record.grant.owner == .watch,
                  VoiceControl.pairingMatches(record.grant.pairing, pairing),
                  let value = record.credential else { throw PrivateWatchError.setup }
            credentials = try value.checked()
            credentialsStored = true
            pendingRelease = try PrivateWatchKeychain.journal() != nil
        } catch { message = "请在 iPhone 上打开 Dot 并连接手表。"; return }
        let id = UUID()
        sessionID = id; self.pairing = pairing
        busy = true; active = false; muted = false; stopped = false; connected = false
        failure = nil; stoppedAt = "idle"; releaseAttempts = []
        latencyStart = tappedAt; latency = ["tap_call": 0]; timingSummary = nil; mark("credentials_ready")
        receivedPackets = 0; sentPackets = 0; eventCount = 0; inputEvents = 0; outputEvents = 0
        transportDiagnostics = [:]
        transcript = DotTranscriptCollector(); conversationID = UUID(); conversationStart = Date()
        transcriptDirty = false; transcriptSavedAt = .distantPast; eventTypes = [:]
        DotHTTPDiagnostics.shared.reset()
        jitterLostPackets = 0; jitterLatePackets = 0; jitterDuplicatePackets = 0; jitterOverflowDrops = 0; inboxDrops = 0; lateAudioTicks = 0
        audio = WatchVoiceAudio()
        // Keep per-step timings in memory; writing a JSON file on every
        // engine startup step serializes disk IO with audio initialization.
        audio.onStartupStep = { [weak self] in
            guard let self, let step = self.audio.startupSteps.last else { return }
            self.mark("audio_" + step)
        }
        let inbox = WatchVoiceInbox()
        self.inbox = inbox
        checkpoint("preparing", message: "正在呼叫 Dot…")
        operation = Task { [weak self] in
            guard let self else { return }
            defer { self.operation = nil }
            // Recover a persisted, known call before allocating another one.
            // Never discard the journal merely to make the next call look fast.
            if pendingRelease {
                self.checkpoint("previous_release", message: "正在结束上次通话…")
                do { try await self.releaseServer(); self.releaseAttempts.append("previous:ok") }
                catch {
                    self.releaseAttempts.append("previous:" + Self.failureCode(error))
                    self.failure = Self.failureCode(error)
                    self.stopped = true
                    self.phase = "release_pending"
                    self.message = self.releaseMessage()
                    self.save()
                    return
                }
            }
            do {
                try self.checkRunning(id)
                self.checkpoint("preparing", message: "正在呼叫 Dot…")
                let http = DotHTTPClient(credentials: credentials)
                // Read-only discovery and thread verification can run alongside
                // the system call, muted audio setup and CPU-only certificate.
                // UDP and server allocation still wait for verified identity
                // and a successful CallKit/audio setup.
                async let verifiedDot = Self.verifyDot(http: http, credentials: credentials,
                                                     pairing: pairing)
                let linkTask = Task.detached(priority: .userInitiated) { try DirectWatchLink() }
                defer { linkTask.cancel() }

                self.mark("callkit_start")
                try await self.callKit.start()
                self.mark("callkit_ready")
                try self.checkRunning(id)
                self.checkpoint("audio_preparing", message: "正在准备音频…")
                try await self.audio.prepare(systemSession: true)
                try self.checkRunning(id)
                try self.audio.startMuted()
                self.mark("audio_ready_muted")
                self.checkpoint("certificate", message: "正在建立安全连接…")
                let link = try await linkTask.value
                self.mark("certificate_ready")
                try self.checkRunning(id)
                self.link = link
                link.setHandlers(audio: { @Sendable packet in inbox.audio(packet) },
                                 event: { @Sendable data in inbox.event(data) })
                self.checkpoint("signaling", message: "正在连接 Dot…")
                let dot = try await verifiedDot
                self.mark("identity_verified")
                try self.checkRunning(id)
                let api = DotVoiceAPI(http: http, stopDeadline: Self.stopDeadline)
                self.api = api
                self.apiCredentialHash = DotHTTPClient.sha256(Data(credentials.accessToken.utf8))
                try PrivateWatchKeychain.saveJournal(WatchCallJournal(dotID: dot.dotID, callID: nil))
                let call: DotVoiceConnection
                self.allocating = true
                self.mark("allocate_start")
                do {
                    call = try await api.create(dot: dot, offerSDP: link.offer)
                    self.allocating = false
                    self.mark("allocate_done")
                } catch {
                    self.allocating = false
                    if !(await api.allocationNeedsReconciliation) { try PrivateWatchKeychain.saveJournal(nil) }
                    throw error
                }
                try PrivateWatchKeychain.saveJournal(WatchCallJournal(dotID: dot.dotID, callID: call.callID))
                try self.checkRunning(id)
                try link.accept(call.answerSDP)
                // Como el iPhone: la conexión de audio (ICE y DTLS) negocia mientras
                // se engancha la llamada. El servidor no conoce la dirección del
                // reloj hasta recibir sus comprobaciones ICE, y «attach» la espera.
                self.checkpoint("transport", message: "正在连接音频…")
                let transport = Task.detached(priority: .userInitiated) { try await link.connect() }
                self.transportTask = transport
                defer { transport.cancel(); self.transportTask = nil }
                self.mark("attach_start")
                try await api.attach(call)
                self.mark("attach_done")
                try self.checkRunning(id)
                try await transport.value
                self.mark("transport_ready")
                try self.checkRunning(id)
                self.connected = true
                try self.audio.enable(muted: false)
                self.active = true
                self.callKit.connected()
                self.mark("voice_ready")
                self.publishTimingSummary()
                self.checkpoint("active", message: "正在听")
                self.startStreaming(id)
            } catch {
                if !self.stopped {
                    self.failure = Self.failureCode(error)
                    self.message = Self.safeMessage(error)
                    self.end(reason: self.failure ?? "connection_failed", preserveMessage: true)
                }
            }
        }
    }

    private nonisolated static func verifyDot(http: DotHTTPClient, credentials: ChatGPTCredentials,
                                             pairing: CharacterPairing) async throws -> DotIdentity {
        guard pairing.appearance?.accountHash == PairedAppearance.hash(Data(credentials.accountID.utf8)) else {
            throw DotError.identityMismatch
        }
        let dot = try await http.discover()
        try Task.checkCancellation()
        guard pairing.appearance?.dotHash == PairedAppearance.hash(Data(dot.dotID.utf8)) else {
            throw DotError.identityMismatch
        }
        try await http.verifyThread(dot)
        try Task.checkCancellation()
        return dot
    }

    func verifyPairing(_ current: CharacterPairing?) {
        guard let pairing, busy else { return }
        guard let current, VoiceControl.pairingMatches(pairing, current) else { end(reason: "pairing_changed"); return }
    }

    func toggleMute() {
        guard active else { return }
        muted.toggle(); audio.setMuted(muted)
        message = muted ? "麦克风已静音" : "正在听"
    }

    /// Silencio pedido desde la pantalla de llamada del sistema.
    private func applyMute(_ value: Bool) {
        guard active, muted != value else { return }
        muted = value; audio.setMuted(value)
        message = value ? "麦克风已静音" : "正在听"
    }

    func receive(_ request: VoiceControl, reply: VoiceControlReply) async {
        // Legacy phone-signaled commands cannot activate a standalone microphone.
        reply.send(request.reply(.failed, error: .invalidMessage))
    }

    func end(reason: String = "user", preserveMessage: Bool = false) {
        guard let id = sessionID, cleanup == nil else { return }
        // Keep retry timing separate from the previous release attempt.
        for key in ["end_confirmed", "system_end_confirmed", "server_stop_confirmed", "local_audio_closed"] { latency.removeValue(forKey: key) }
        mark("tap_end")
        if !preserveMessage { message = "正在关闭本地音频…" }
        // Cancel read-only work, attach and transport waits; never cancel the
        // allocation request before its call ID has been safely journaled.
        callKit.cancelStart()
        if !allocating { operation?.cancel() }
        stopLocal(reason: reason)
        if !preserveMessage && audio.fullyClosed { message = "本地音频已关闭，正在挂断…" }
        cleaningUp = true
        cleanup = Task { [weak self] in
            guard let self else { return }
            defer { self.cleanup = nil; self.cleaningUp = false }
            // CallKit termination no longer waits for signaling/creation to
            // finish. Its own pending start transaction is coordinated inside
            // WatchCallKit. The server stop follows the allocation response if
            // one is in flight and runs concurrently with system termination.
            let systemEnd = Task { @MainActor in
                self.mark("system_end_start")
                let released = await self.callKit.finish()
                self.mark("system_end_done")
                if released { self.mark("system_end_confirmed") }
                if released && !preserveMessage && self.audio.fullyClosed {
                    self.message = "本机通话已结束，正在确认服务端释放…"
                }
                return released
            }
            await self.operation?.value
            let localAudioReleased = self.audio.close()
            if localAudioReleased, self.latency["local_audio_closed"] == nil { self.mark("local_audio_closed") }
            self.mark("server_stop_start")
            var serverReleased = false
            do {
                try await self.releaseServer()
                self.releaseAttempts.append("ok")
                serverReleased = true
                self.mark("server_stop_confirmed")
            } catch {
                self.failure = Self.failureCode(error)
                self.releaseAttempts.append(Self.failureCode(error))
            }
            self.mark("server_stop_done")
            let systemReleased = await systemEnd.value
            self.storeConversation(final: true)
            guard self.sessionID == id else { return }
            if localAudioReleased && systemReleased && serverReleased {
                self.lastClosedID = id; self.sessionID = nil; self.pairing = nil; self.busy = false
                self.phase = "idle"
                self.mark("end_confirmed")
                if !preserveMessage { self.message = "通话已结束" }
            } else {
                // Keep the known call ID / uncertain-allocation journal, and make
                // the distinction between local hangup and acknowledged release.
                self.phase = "release_pending"
                if !localAudioReleased || !systemReleased {
                    self.message = "系统音频释放未确认，请再次轻点「挂断」。"
                } else {
                    self.message = self.releaseMessage()
                }
            }
            self.publishTimingSummary()
            self.save()
        }
    }

    private func releaseMessage() -> String {
        if let journal = try? PrivateWatchKeychain.journal(), journal.callID == nil {
            return "本机通话已结束，但上次分配结果不明。请保留诊断，确认服务端会话后再拨打。"
        }
        if failure == "http_401" {
            return "本机通话已结束。请重新登录并连接手表，再轻点「挂断」。"
        }
        return "本机通话已结束，上次会话释放未确认。请轻点「挂断」重试。"
    }

    private func stopLocal(reason: String) {
        if !stopped { stoppedAt = phase }
        stopped = true; active = false; level = 0
        mutePending = false
        // Close the microphone and player first, before transport closure or
        // transcript IO. No speech can be captured while the server responds.
        stream?.cancel(); stream = nil
        let closed = audio.close()
        mark("local_audio_close_returned")
        if closed { mark("local_audio_closed") }
        transportTask?.cancel()
        inboxDrops = inbox?.droppedPackets ?? inboxDrops
        inbox?.close(); inbox = nil
        if let link { transportDiagnostics = link.diagnostics }
        link?.close(); link = nil
        phase = "stopping"
        if reason != "user" && reason != "phone_ended" { failure = reason }
        save()
    }

    private func startStreaming(_ id: UUID) {
        guard stream == nil, let link, let inbox else { return }
        stream = Task { [weak self] in
            var jitter = OpusJitterBuffer(), tick = 0
            var next = ContinuousClock.now
            while !Task.isCancelled {
                guard let self, self.active, self.sessionID == id else { break }
                let now = ContinuousClock.now
                if next.duration(to: now) > .milliseconds(10) { self.lateAudioTicks += 1 }
                // Retain the 20 ms cadence rather than adding scheduling drift
                // each cycle. Long suspension cannot cause an unbounded catch-up.
                if next.duration(to: now) > .milliseconds(60) { next = now }
                next = next.advanced(by: .milliseconds(20))
                do {
                    guard link.healthy else { throw WatchVoiceFailure.transport }
                    let (packets, events) = inbox.drain()
                    self.receivedPackets += packets.count; self.eventCount += events.count
                    for packet in packets { jitter.insert(sequence: packet.sequence, payload: packet.payload, at: now) }
                    for data in events { if self.activity(data) { jitter.reset() } }
                    // Decode until a small PCM cushion is scheduled. Server Opus
                    // packets may represent 10–120 ms, rather than our 20 ms input.
                    for _ in 0..<12 where self.audio.queuedPlaybackFrames < 5_760 && jitter.count > 0 {
                        guard let packet = jitter.pop(at: now) else { break }
                        try self.audio.play(packet)
                    }
                    self.jitterLostPackets = jitter.lostPackets
                    self.jitterLatePackets = jitter.latePackets
                    self.jitterDuplicatePackets = jitter.duplicatePackets
                    self.jitterOverflowDrops = jitter.overflowDrops
                    self.inboxDrops = inbox.droppedPackets
                    for packet in try self.audio.outgoing() { try link.sendOpus(packet); self.sentPackets += 1 }
                    tick += 1
                    if tick % 5 == 0 { self.level = self.audio.level }
                    // Escribir el informe cada segundo retrasaba un ciclo de audio por segundo.
                    if tick % 250 == 0 { self.save() }
                    try await Task.sleep(until: next, clock: .continuous)
                } catch {
                    if !Task.isCancelled {
                        self.end(reason: (error as? WatchVoiceFailure)?.rawValue ?? (error is LinkError ? "transport" : "audio_failed"))
                    }
                    break
                }
            }
            jitter.reset()
        }
    }

    private func releaseServer() async throws {
        if let api, let call = await api.ownedConnection {
            do { try await api.stop(call) }
            catch DotError.http(401) {
                // A renewed token must also be usable to release the old call.
                guard let credentials = try PrivateWatchKeychain.record()?.credential?.checked(),
                      DotHTTPClient.sha256(Data(credentials.accessToken.utf8)) != apiCredentialHash else {
                    throw DotError.http(401)
                }
                let renewed = DotVoiceAPI(http: DotHTTPClient(credentials: credentials), stopDeadline: Self.stopDeadline)
                try await renewed.stopRecovered(dotID: call.dotID, callID: call.callID)
                self.api = nil
            }
        } else if let journal = try PrivateWatchKeychain.journal() {
            guard let callID = journal.callID,
                  let credentials = try PrivateWatchKeychain.record()?.credential?.checked() else { throw PrivateWatchError.release }
            let recovered = DotVoiceAPI(http: DotHTTPClient(credentials: credentials), stopDeadline: Self.stopDeadline)
            try await recovered.stopRecovered(dotID: journal.dotID, callID: callID)
        }
        if let api, await api.allocationNeedsReconciliation { throw PrivateWatchError.release }
        try PrivateWatchKeychain.saveJournal(nil)
        api = nil; apiCredentialHash = nil
    }

    /// Called before granting phone/CarPlay permission or deleting a token.
    func releaseForHandover() async throws {
        if sessionID == nil, try PrivateWatchKeychain.journal() != nil { sessionID = UUID(); busy = true }
        if busy { end(reason: "handover"); await cleanup?.value }
        guard !busy, audio.fullyClosed, callKit.released, try PrivateWatchKeychain.journal() == nil else { throw PrivateWatchError.release }
    }

    private func activity(_ data: Data) -> Bool {
        guard let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { countEvent("no_json"); return false }
        guard let type = value["type"] as? String else { countEvent("sin_tipo:" + Self.safeKeys(value)); return false }
        countEvent(type)
        if transcript.consume(value) { transcriptDirty = true; storeConversation() }
        switch type {
        case "input_audio_buffer.speech_started":
            if !muted { message = "正在听"; audio.interruptPlayback(); return true }
        case "response.created": if !muted { message = "正在思考" }
        case "response.audio_transcript.delta", "response.output_audio_transcript.delta": outputEvents += 1; if !muted { message = "正在说话" }
        case "conversation.item.input_audio_transcription.completed": inputEvents += 1
        case "response.done": if !muted { message = "正在听" }
        case "error": end(reason: "service_error")
        default: break // No tool execution or approval substitution.
        }
        return false
    }
    private func countEvent(_ name: String) {
        let safe = name.range(of: "^[A-Za-z0-9_.:,-]{1,80}$", options: .regularExpression) != nil ? name : "otro"
        if eventTypes[safe] != nil || eventTypes.count < 60 { eventTypes[safe, default: 0] += 1 }
    }
    private static func safeKeys(_ value: [String: Any]) -> String {
        value.keys.filter { $0.range(of: "^[a-z_]{1,24}$", options: .regularExpression) != nil }.sorted().prefix(6).joined(separator: ",")
    }
    /// Guarda la conversación como mucho cada 5 s durante la llamada y siempre al colgar.
    private func storeConversation(final: Bool = false) {
        guard transcriptDirty || final else { return }
        guard final || Date().timeIntervalSince(transcriptSavedAt) >= 5 else { return }
        let lines = transcript.lines
        guard !lines.isEmpty else { return }
        WatchCallHistory.shared.save(DotConversation(id: conversationID, startedAt: conversationStart, endedAt: final ? Date() : nil, lines: lines))
        transcriptDirty = false; transcriptSavedAt = Date()
    }
    private func checkRunning(_ id: UUID) throws {
        try Task.checkCancellation()
        guard !stopped, sessionID == id else { throw WatchVoiceFailure.stopped }
    }
    private func mark(_ step: String) {
        let time = latencyStart.duration(to: .now).components
        latency[step] = Int(time.seconds * 1_000 + time.attoseconds / 1_000_000_000_000_000)
    }
    private func publishTimingSummary() {
        func elapsed(_ end: String, from start: String) -> String? {
            guard let finish = latency[end], let begin = latency[start], finish >= begin else { return nil }
            return String(format: "%.1f 秒", Double(finish - begin) / 1_000)
        }
        var values: [String] = []
        if let value = elapsed("voice_ready", from: "tap_call") { values.append("呼叫 " + value) }
        if let value = elapsed("local_audio_closed", from: "tap_end") { values.append("本地音频关闭 " + value) }
        if let value = elapsed("end_confirmed", from: "tap_end") { values.append("挂断确认 " + value) }
        else if phase == "release_pending" { values.append("释放待确认") }
        timingSummary = values.isEmpty ? nil : values.joined(separator: " · ")
    }

    private func checkpoint(_ phase: String, message: String) { self.phase = phase; self.message = message; save() }
    private func save() {
        let report: [String: Any] = ["schema": 5, "latency_milestones_ms": latency, "audio_startup_steps": audio.startupSteps, "phase": phase, "stopped_at_phase": stoppedAt, "active": active, "muted": muted,
            "build": "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"))",
            "updated_at": ISO8601DateFormatter().string(from: Date()), "failure": failure as Any? ?? NSNull(),
            "captured_frames": audio.capturedFrames, "scheduled_playback_frames": audio.playedFrames,
            "received_rtp_packets": receivedPackets, "sent_rtp_packets": sentPackets, "data_events": eventCount,
            "capture_sample_rate": audio.captureSampleRate, "resampled_frames": audio.resampledFrames, "encoded_frames": audio.encodedFrames,
            "dropped_capture_frames": audio.droppedCaptureFrames, "dropped_resampled_frames": audio.droppedResampledFrames,
            "playback_empty_refills": audio.emptyPlaybackRefills, "late_audio_ticks": lateAudioTicks,
            "inbox_dropped_packets": inboxDrops, "jitter_missing_packets": jitterLostPackets,
            "jitter_late_packets": jitterLatePackets, "jitter_duplicate_packets": jitterDuplicatePackets, "jitter_overflow_drops": jitterOverflowDrops,
            "input_transcript_events": inputEvents, "output_transcript_events": outputEvents,
            "event_types": eventTypes, "transcript_lines": transcript.lines.count,
            "audio_released": audio.fullyClosed, "credentials_stored": credentialsStored,
            "session_owner": "watch", "phone_heartbeat_required": false, "audio_file_written": false,
            "transport": link?.diagnostics ?? transportDiagnostics,
            "http": DotHTTPDiagnostics.shared.snapshot, "release_attempts": releaseAttempts,
            "callkit": callKit.diagnostics]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: .sortedKeys) {
            try? CompanionStorage.write(data, to: URL.documentsDirectory.appendingPathComponent("voice-diagnostics.json"))
        }
    }
    private static func safeMessage(_ error: Error) -> String {
        if error as? WatchVoiceFailure == .permission { return "请在手表的「设置」中允许 Dot 使用麦克风。" }
        if error as? DotError == .http(401) { return "登录已过期。请在 iPhone 的 Safari 中重新登录，再连接手表。" }
        if error as? DotError == .identityMismatch { return "你的 Dot 已更改。请刷新后重新连接。" }
        switch error as? VoiceControlError {
        case .setupNeeded: return "请在 iPhone 上打开 Dot 并完成登录。"
        case .pairingMismatch: return "请在 iPhone 上刷新 Dot 后重试。"
        case .busy: return "请先挂断 iPhone 上的 Dot 通话。"
        default: return "未能接通。请检查手表的无线局域网或蜂窝网络。"
        }
    }
    private static func failureCode(_ error: Error) -> String {
        (error as? WatchVoiceFailure)?.rawValue ?? (error as? LinkError)?.rawValue ?? (error as? PrivateWatchError)?.rawValue ?? safeFailure(error)
    }
    private static func safeFailure(_ error: Error) -> String {
        if case .http(let status) = error as? DotError { return "http_\(status)" }
        if let error = error as? URLError { return "network_\(error.code.rawValue)" }
        return "connection_failed"
    }
}
/// Registra la conversación con Dot como llamada del sistema (CallKit).
/// watchOS solo permite la conexión UDP del audio mientras hay una llamada
/// CallKit en curso (Apple TN3135, watchOS 9 o posterior). El sistema activa y
/// desactiva la sesión de audio; la app no la toca mientras dura la llamada.
@MainActor final class WatchCallKit: NSObject {
    private let provider: CXProvider
    private let controller = CXCallController()
    private var callID: UUID?
    private var ending = false
    private var startCancelled = false
    private var startRequestPending = false
    private var generation = 0
    private var audioActive = false
    private var activationWaiter: CheckedContinuation<Void, Error>?
    private var steps: [String] = []
    private var lastError = "none"
    var onSystemEnd: (() -> Void)?
    var onSystemMute: ((Bool) -> Void)?

    override init() {
        let configuration = CXProviderConfiguration()
        configuration.supportsVideo = false
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportedHandleTypes = [.generic]
        provider = CXProvider(configuration: configuration)
        super.init()
        provider.setDelegate(self, queue: .main)
    }

    var released: Bool { callID == nil && !audioActive && !startRequestPending }

    var diagnostics: [String: Any] {
        ["steps": steps, "error": lastError, "audio_active": audioActive,
         "call_open": callID != nil, "start_pending": startRequestPending, "released": released]
    }

    /// Request an outgoing system call, then wait for audio activation. A
    /// user hangup wakes the activation waiter immediately (not after 10 s).
    func start() async throws {
        try Task.checkCancellation()
        guard released, !ending else { throw WatchVoiceFailure.callkit }
        steps = []; lastError = "none"; startCancelled = false
        generation += 1
        let current = generation
        steps.append("request_start")
        // Some watchOS versions transiently reject launch from a complication.
        // Retain the existing retry window, but never retry after End.
        var attempt = 0
        while true {
            try Task.checkCancellation()
            guard generation == current, !ending, !startCancelled else { throw WatchVoiceFailure.stopped }
            let id = UUID()
            callID = id
            startRequestPending = true
            do {
                try await request(CXStartCallAction(call: id, handle: CXHandle(type: .generic, value: "Dot")))
                startRequestPending = false
                break
            } catch {
                startRequestPending = false
                let value = error as NSError
                let timedOut = error as? WatchVoiceFailure == .callkit
                // A timed-out transaction may still have reached CallKit. Keep
                // its ID so finish() can report/terminate it; stale start actions
                // are explicitly rejected by the delegate.
                if !timedOut { callID = nil }
                let invalid = value.domain == CXErrorDomainRequestTransaction
                    && value.code == CXErrorCodeRequestTransactionError.Code.invalidAction.rawValue
                guard invalid, attempt < 6, generation == current, !ending, !startCancelled else {
                    lastError = timedOut ? "start_transaction_timeout" : Self.code(error)
                    throw WatchVoiceFailure.callkit
                }
                attempt += 1
                steps.append("retry_invalid_action")
                try await Task.sleep(for: .milliseconds(500))
            }
        }
        try Task.checkCancellation()
        guard generation == current, !ending, !startCancelled else { throw WatchVoiceFailure.stopped }
        steps.append("start_accepted")
        if !audioActive {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                activationWaiter = continuation
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(10))
                    guard let self, self.generation == current, let waiter = self.activationWaiter else { return }
                    self.activationWaiter = nil
                    self.lastError = "activation_timeout"
                    waiter.resume(throwing: WatchVoiceFailure.callkit)
                }
            }
        }
        try Task.checkCancellation()
        guard generation == current, !ending, !startCancelled else { throw WatchVoiceFailure.stopped }
        steps.append("audio_ready")
    }

    func cancelStart() {
        startCancelled = true
        if let waiter = activationWaiter {
            activationWaiter = nil
            waiter.resume(throwing: WatchVoiceFailure.stopped)
        }
    }

    func connected() {
        guard let callID else { return }
        provider.reportOutgoingCall(with: callID, connectedAt: Date())
        steps.append("connected")
    }

    /// Close CallKit while server cleanup proceeds. Only wait for a pending
    /// system start transaction, not the HTTP allocation or transport.
    func finish() async -> Bool {
        cancelStart()
        ending = true
        defer { ending = false }
        while startRequestPending {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if let id = callID {
            steps.append("request_end")
            do { try await request(CXEndCallAction(call: id)) }
            catch {
                lastError = Self.code(error)
                provider.reportCall(with: id, endedAt: nil, reason: .failed)
                if !audioActive { callID = nil }
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !released, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if !released { steps.append("deactivate_or_end_timeout") }
        // A timeout is not proof that AVAudioSession has deactivated.
        return released
    }

    /// A one-shot continuation gates a transaction callback and its watchdog.
    /// A late callback is ignored; the end path still uses the original UUID.
    @MainActor private final class TransactionReply {
        var waiter: CheckedContinuation<Void, Error>?
        var timeout: Task<Void, Never>?
        init(_ waiter: CheckedContinuation<Void, Error>) { self.waiter = waiter }
        func complete(_ error: Error?) {
            guard let waiter else { return }
            self.waiter = nil
            timeout?.cancel(); timeout = nil
            if let error { waiter.resume(throwing: error) } else { waiter.resume() }
        }
    }

    private func request(_ action: CXAction) async throws {
        let transaction = CXTransaction(action: action)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let reply = TransactionReply(continuation)
            controller.request(transaction) { error in
                Task { @MainActor in reply.complete(error) }
            }
            reply.timeout = Task { @MainActor in
                do { try await Task.sleep(for: .seconds(5)) }
                catch { return }
                reply.complete(WatchVoiceFailure.callkit)
            }
        }
    }

    /// Código de error sin datos: dominio corto y número.
    private static func code(_ error: Error) -> String {
        let value = error as NSError
        return "\(value.domain.split(separator: ".").last ?? "unknown")_\(value.code)"
    }
}

extension WatchCallKit: @preconcurrency CXProviderDelegate {
    func providerDidReset(_ provider: CXProvider) {
        steps.append("reset"); audioActive = false; callID = nil
        if let waiter = activationWaiter { activationWaiter = nil; waiter.resume(throwing: WatchVoiceFailure.callkit) }
        onSystemEnd?()
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        guard action.callUUID == callID, !startCancelled, !ending else {
            action.fail()
            return
        }
        do { try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: []) }
        catch { lastError = "category"; action.fail(); return }
        provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date())
        steps.append("start_performed")
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        let external = !ending && action.callUUID == callID
        if action.callUUID == callID { callID = nil }
        steps.append(external ? "ended_by_system" : "end_performed")
        action.fulfill()
        if external { onSystemEnd?() }
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        guard action.callUUID == callID, !ending, !startCancelled else { action.fail(); return }
        action.fulfill()
        onSystemMute?(action.isMuted)
    }

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        audioActive = true; steps.append("did_activate")
        if !startCancelled, !ending, let waiter = activationWaiter { activationWaiter = nil; waiter.resume() }
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        audioActive = false; steps.append("did_deactivate")
    }
}
/// Una conversación con Dot hecha desde el reloj: lo que dijo cada uno según la
/// transcripción que llega durante la llamada. Solo se guarda en el reloj.
struct DotConversation: Codable, Identifiable, Hashable, Sendable {
    struct Line: Codable, Hashable, Sendable {
        enum Speaker: String, Codable, Sendable { case me, dot }
        var speaker: Speaker
        var text: String
    }
    var id: UUID
    var startedAt: Date
    var endedAt: Date?
    var lines: [Line]
}

/// Reúne la transcripción a partir de los eventos de Dot (formato de la API
/// Realtime). Cada intervención queda en el orden en que apareció por primera vez.
/// Solo toma lo hablado: tu voz transcrita y la voz o el texto de Dot.
struct DotTranscriptCollector {
    private var order: [String] = []
    private var speakers: [String: DotConversation.Line.Speaker] = [:]
    private var texts: [String: String] = [:]
    private var finals: Set<String> = []
    private var openAnonymous: [DotConversation.Line.Speaker: String] = [:]
    private var anonymous = 0

    var lines: [DotConversation.Line] {
        order.compactMap { id in
            let text = (texts[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, let speaker = speakers[id] else { return nil }
            return DotConversation.Line(speaker: speaker, text: text)
        }
    }

    /// true si el evento traía texto de la conversación.
    mutating func consume(_ event: [String: Any]) -> Bool {
        let type = event["type"] as? String ?? ""
        let itemID = event["item_id"] as? String
        switch type {
        case "input_transcript.added":
            return addPiece(.me, (event["item"] as? [String: Any])?["text"] as? String)
        case "output_transcript.added":
            return addPiece(.dot, (event["item"] as? [String: Any])?["text"] as? String)
        case "turn.done":
            guard let turn = event["turn"] as? [String: Any], let role = turn["role"] as? String,
                  role == "user" || role == "assistant" else { return false }
            return finishTurn(role == "user" ? .me : .dot, turn["transcript"] as? String)
        case "input_audio_buffer.committed":
            if let itemID { reserve(itemID, .me) }
            return false
        case "conversation.item.input_audio_transcription.delta":
            return append(itemID, .me, event["delta"] as? String)
        case "conversation.item.input_audio_transcription.completed":
            return finish(itemID, .me, event["transcript"] as? String)
        case "response.audio_transcript.delta", "response.output_audio_transcript.delta",
             "response.text.delta", "response.output_text.delta":
            return append(itemID, .dot, event["delta"] as? String)
        case "response.audio_transcript.done", "response.output_audio_transcript.done":
            return finish(itemID, .dot, event["transcript"] as? String)
        case "response.text.done", "response.output_text.done":
            return finish(itemID, .dot, event["text"] as? String)
        default:
            // Eventos con el elemento entero: conversation.item.*, response.output_item.done, response.done.
            var found = false
            if let item = event["item"] as? [String: Any] { found = consume(item: item) || found }
            if let output = (event["response"] as? [String: Any])?["output"] as? [[String: Any]] {
                for item in output { found = consume(item: item) || found }
            }
            return found
        }
    }

    private mutating func consume(item: [String: Any]) -> Bool {
        guard let id = item["id"] as? String, let role = item["role"] as? String else { return false }
        let content = item["content"] as? [[String: Any]] ?? []
        let speaker: DotConversation.Line.Speaker
        let parts: [String]
        switch role {
        case "user":
            // Solo la voz transcrita: el texto escrito de un usuario puede ser contexto interno.
            speaker = .me
            parts = content.filter { ($0["type"] as? String) == "input_audio" }.compactMap { $0["transcript"] as? String }
        case "assistant":
            speaker = .dot
            parts = content.compactMap { ($0["transcript"] as? String) ?? ($0["text"] as? String) }
        default:
            return false
        }
        reserve(id, speaker)
        let text = parts.joined(separator: " ")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return finish(id, speaker, text)
    }

    private var openTurn: [DotConversation.Line.Speaker: String] = [:]
    private var lastTurn: [DotConversation.Line.Speaker: String] = [:]
    private var lastPieceSpeaker: DotConversation.Line.Speaker?

    /// Trozo de transcripción de Dot (`*_transcript.added`). Si repite o amplía lo
    /// que ya había, lo sustituye; si no, lo añade al turno abierto de quien habla.
    private mutating func addPiece(_ speaker: DotConversation.Line.Speaker, _ text: String?) -> Bool {
        guard let text, !text.isEmpty else { return false }
        // Dot no siempre cierra el turno: si ha hablado el otro, esto es un turno nuevo.
        if let other = lastPieceSpeaker, other != speaker { openTurn[speaker] = nil }
        lastPieceSpeaker = speaker
        if let id = openTurn[speaker] {
            let current = texts[id] ?? ""
            if text.hasPrefix(current) { texts[id] = text }
            else if current.hasSuffix(text) { return false }
            else { texts[id] = current + text }
            return true
        }
        if let id = lastTurn[speaker], let current = texts[id], current == text || current.hasSuffix(text) { return false }
        let id = newTurn(speaker)
        texts[id] = text
        openTurn[speaker] = id
        return true
    }

    /// Fin de turno (`turn.done`): la frase completa sustituye a los trozos.
    private mutating func finishTurn(_ speaker: DotConversation.Line.Speaker, _ text: String?) -> Bool {
        let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // El turno abierto, o el último de quien habla si aún no se había cerrado.
        if let id = openTurn[speaker] ?? lastTurn[speaker].flatMap({ finals.contains($0) ? nil : $0 }) {
            openTurn[speaker] = nil
            finals.insert(id)
            let current = texts[id] ?? ""
            if !trimmed.isEmpty, !(current.hasPrefix(trimmed) && current.count > trimmed.count) { texts[id] = trimmed }
            return !(texts[id] ?? "").isEmpty
        }
        guard !trimmed.isEmpty else { return false }
        if let id = lastTurn[speaker], (texts[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == trimmed { return false }
        let id = newTurn(speaker)
        texts[id] = trimmed
        finals.insert(id)
        return true
    }

    private mutating func newTurn(_ speaker: DotConversation.Line.Speaker) -> String {
        anonymous += 1
        let id = "turno-\(anonymous)"
        reserve(id, speaker)
        lastTurn[speaker] = id
        return id
    }

    private mutating func key(_ id: String?, _ speaker: DotConversation.Line.Speaker) -> String {
        if let id { return id }
        if let open = openAnonymous[speaker] { return open }
        anonymous += 1
        let open = "sin-id-\(anonymous)"
        openAnonymous[speaker] = open
        return open
    }

    private mutating func reserve(_ id: String, _ speaker: DotConversation.Line.Speaker) {
        guard speakers[id] == nil else { return }
        order.append(id); speakers[id] = speaker; texts[id] = ""
    }

    private mutating func append(_ id: String?, _ speaker: DotConversation.Line.Speaker, _ delta: String?) -> Bool {
        guard let delta, !delta.isEmpty else { return false }
        let id = key(id, speaker)
        reserve(id, speaker)
        guard !finals.contains(id) else { return false }
        texts[id, default: ""] += delta
        return true
    }

    private mutating func finish(_ id: String?, _ speaker: DotConversation.Line.Speaker, _ text: String?) -> Bool {
        let resolved = key(id, speaker)
        if id == nil { openAnonymous[speaker] = nil }
        reserve(resolved, speaker)
        finals.insert(resolved)
        let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return !(texts[resolved] ?? "").isEmpty }
        texts[resolved] = trimmed
        return true
    }
}

/// Las conversaciones guardadas en el reloj, una por archivo, las más recientes primero.
@MainActor final class WatchCallHistory: ObservableObject {
    static let shared = WatchCallHistory()
    @Published private(set) var conversations: [DotConversation] = []
    private let directory = URL.applicationSupportDirectory.appendingPathComponent("通话记录", isDirectory: true)
    private static let limit = 100

    private init() { load() }

    func load() {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        conversations = files.filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(DotConversation.self, from: Data(contentsOf: $0)) }
            .sorted { $0.startedAt > $1.startedAt }
    }

    func save(_ conversation: DotConversation) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(conversation)
                .write(to: file(conversation.id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { return }
        if let index = conversations.firstIndex(where: { $0.id == conversation.id }) { conversations[index] = conversation }
        else { conversations.insert(conversation, at: 0) }
        if conversations.count > Self.limit { delete(conversations.dropFirst(Self.limit).map(\.id)) }
    }

    func delete(_ ids: [UUID]) {
        for id in ids { try? FileManager.default.removeItem(at: file(id)) }
        conversations.removeAll { ids.contains($0.id) }
    }

    private func file(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }
}
#endif
