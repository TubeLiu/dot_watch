#if PERSONAL_DIAGNOSTICS
import SwiftUI
import AVFAudio
import Synchronization
import DotCompanion
import DotCore
import DirectWatchLink
import WatchAudioKit
@preconcurrency import CallKit
@preconcurrency import WatchConnectivity

/// Networking callbacks only touch this bounded, thread-safe inbox. No UI
/// actor, transcript, SDK audio buffer, or account credential crosses a callback.
private final class WatchVoiceInbox: Sendable {
    private struct State: Sendable {
        var closed = false
        var packets: [(WatchOpusPacket, ContinuousClock.Instant)] = []
        var events: [(Data, ContinuousClock.Instant)] = []
        var droppedPackets = 0
        var firstPacket: ContinuousClock.Instant?
    }
    private let state = Mutex(State())
    func audio(_ packet: WatchOpusPacket) {
        state.withLock { value in
            guard !value.closed else { return }
            // 2 s de paquetes de 20 ms: con 32 se tiraba voz de Dot cuando la red la entregaba a ráfagas.
            if value.packets.count >= 100 { value.packets.removeFirst(); value.droppedPackets += 1 }
            let received = ContinuousClock.now
            if value.firstPacket == nil { value.firstPacket = received }
            value.packets.append((packet, received))
        }
    }
    func event(_ data: Data) {
        state.withLock { value in
            guard !value.closed, data.count <= 64 * 1024 else { return }
            // A burst of initial context must not evict the warm/start pair.
            if value.events.count >= 32 { value.events.removeFirst() }
            value.events.append((data, .now))
        }
    }
    func drain() -> ([(WatchOpusPacket, ContinuousClock.Instant)], [(Data, ContinuousClock.Instant)]) {
        state.withLock { value in
            let result = (value.packets, value.events)
            value.packets.removeAll(); value.events.removeAll()
            return result
        }
    }
    func close() { state.withLock { $0.closed = true; $0.packets.removeAll(); $0.events.removeAll() } }
    var firstPacket: ContinuousClock.Instant? { state.withLock { $0.firstPacket } }
    var droppedPackets: Int { state.withLock { $0.droppedPackets } }
}

@MainActor final class WatchVoiceController: ObservableObject {
    @Published private(set) var message = "可以呼叫了"
    @Published private(set) var busy = false
    @Published private(set) var active = false
    @Published private(set) var cleaningUp = false
    @Published private(set) var muted = false
    @Published private(set) var level = 0.0
    @Published private(set) var preconnecting = false
    @Published private(set) var dialWindow: VoiceDialWindow?
    private var route: DotVoiceAPI.Route = .legacy
    private var stopOutcome: DotVoiceAPI.StopOutcome?
    private var preparedDial = false
    private var autoPlan = VoiceAutoPreparation()
    private var autoPrepared = false
    private var allowNextPreparation = false
    private var preparedKey: VerificationKey?
    private var preparedAudio: Task<Void, Error>?
    private var transportStart: VoiceTransportStart?
    private var heldTicket: DotVoiceConnection?
    private var earlySetup: Task<Void, Error>?
    private var earlyLink: Task<ContinuousClock.Instant, Error>?
    private var deferredUDP: (id: UUID, key: VerificationKey, link: DirectWatchLink,
                              expires: ContinuousClock.Instant)?
    private var transportStartSource = "serial"
    private var preflightAtDial = "not_started"
    private var initialTicketMS: Int?
    private var wakeTicketMS: Int?
    private var wakeTicketChecks = 0
    private var wakeTicketState = "not_needed"
    private var maintenanceRead: Task<ContinuousClock.Instant, Error>?
    private var reservationOutcome = "none"
    private var idleVerification = "not_needed"
    private var resumeVerification = "not_needed"
    private var expiryVerification = "not_needed"
    private var inactiveExpiry: Task<Void, Never>?
    private var visibilityResumes = 0
    private var currentHold: ContinuousClock.Instant?
    private var lastHoldMS: Int?
    private var renewPreflight: Task<Void, Never>?
    private var bootstrapStartedAt: ContinuousClock.Instant?
    private var readyInstant: ContinuousClock.Instant?
    private var openingLevels: [String: [String: Int]]?
    private var openingOutput: VoiceOutputState?
    private static let quietPrompt = "已接通，Dot 还没出声。可以先说一句。"
    private var sessionID: UUID?
    private let diagnostics = VoiceDiagnosticArchive(directory: .documentsDirectory)
    private var diagnosticCall: UUID?
    private var recoveryTarget: (key: VerificationKey, callID: String)?
    var onReleaseFinished: ((_ recovering: Bool) -> Void)?
    // Keep busy true while release is pending, even on the home screen.
    var locallyEnded: Bool { stopped && audio.fullyClosed }
    var localIOSilenced: Bool { stopped && timing.milestones["local_io_silenced"] != nil }
    var needsReleaseRetry: Bool { busy && stopped && !cleaningUp }
    var unusedPreparation: Bool { preparedDial && timing.milestones["tap_call"] == nil }
    var releasingUnusedTicket: Bool { cleaningUp && unusedPreparation }
    private var pairing: CharacterPairing?
    private var operation: Task<Void, Never>?
    private var cleanup: Task<Void, Never>?
    private var stream: Task<Void, Never>?
    private struct VerificationKey: Equatable, Sendable {
        let grant: PrivateWatchGrant
        let pairing: CharacterPairing
        let tokenHash: String
    }
    private struct Read: Sendable {
        let verification: DotVoiceVerification
        let network: [String: Int]
        let origin: String
    }
    private typealias Preflight = VoicePreflight<VerificationKey, Read>
    // One fresh local peer and its matching offer. No SDP leaves the watch
    // until an explicit prepare/dial and the existing authorization checks pass.
    private struct LocalOffer: Sendable {
        let link: DirectWatchLink
        let sdp: String
        let preparationMS: Int
        nonisolated init() throws {
            let start = ContinuousClock.now
            link = try DirectWatchLink()
            sdp = link.offer
            let duration = start.duration(to: .now).components
            preparationMS = Int(duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000)
        }
    }
    private typealias OfferPreflight = VoicePreflight<VerificationKey, LocalOffer>
    private let offerPreflight = OfferPreflight()
    private var offerSource = "pending"
    private var offerPreparationMS: Int?
    private typealias Target = DotVoiceVerification.Target
    private struct Hint: Sendable {
        let target: Target
        let origin: String
    }
    private var threadHint: VoiceThreadHint<VerificationKey, Hint>?
    private var identityHint = "none"
    private var phoneSync = "no_sync_this_launch"
    private var latestPushMS: Int64?
    private(set) var pushStatus = "not_received"
    private var pushListener: (key: VerificationKey, id: UUID, sender: AsyncStream<Target>.Continuation)?
    private var lastHintRequest: ContinuousClock.Instant?
    private var hintRequestState = "not_requested"
    private var phoneSyncAt: Date?
    private var hintState = "empty_this_launch"
    private var dialHintState = "none"
    private var dialSync = "none"
    private var dialSyncAt: String?
    private var dialEntryMS: Int?
    private var identityMode = "pending"
    private var identityTimings: [String: Int] = [:]
    private let preflight = Preflight()
    private var identitySource = "pending"
    private var media = VoiceMediaGate()
    private var scene = "unknown"
    private var sceneAtEnd = "unknown"
    private var sceneAtStop = "unknown"
    private var endSource = "none"
    private var api: DotVoiceAPI?
    private var apiCredentialHash: String?
    // Do not cancel an allocation while its call ID is still unknown.
    private var allocating = false
    private var timing = VoiceCallTiming()
    private let stopPolicy: DotStopPolicy = .watchDefault
    private var stopPoolTask: Task<Void, Never>?
    private var stopPoolState = "not_started"
    private var audio = WatchVoiceAudio()
    private let callKit = WatchCallKit()
    private var link: DirectWatchLink?
    private var transportDiagnostics: [String: Any] = [:]
    private var shutdownResult = "not_started"
    private var goodbyeResult = "not_attempted"
    private var inbox: WatchVoiceInbox?
    private var stopped = false
    private var phase = "idle"
    private var stoppedAt = "idle"
    private var failure: String?
    private var releaseFailure: String?
    /// One outcome per cleanup pass. HTTP diagnostics retain individual STOP requests.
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
    private var conversationEnd: Date?
    private var transcriptDirty = false
    private var transcriptSavedAt = Date.distantPast
    /// Tipos de evento recibidos, solo el nombre y el recuento, para el diagnóstico.
    private var eventTypes: [String: Int] = [:]
    private var jitterLostPackets = 0
    private var jitterLatePackets = 0
    private var jitterDuplicatePackets = 0
    private var jitterOverflowDrops = 0
    private var overflowBeforeSession = 0
    private var packetsBeforeSession = 0
    private var inboxDrops = 0
    private var dropsAtTransport: Int?
    private var dropsAtAttach: Int?
    private var lateAudioTicks = 0
    private var observers: [NSObjectProtocol] = []
    var canSyncSignIn: Bool { !active && (!busy || (stopped && operation == nil && cleanup == nil && audio.fullyClosed && callKit.released)) }

    /// A suspended process may be replaced while waiting for a tap or
    /// for STOP confirmation. Recover only its owned, unused ticket.
    func recoverUnusedPreparation(_ pairing: CharacterPairing) {
        guard scene == "active", !busy, !stopped, !active, sessionID == nil, diagnosticCall == nil,
              operation == nil, cleanup == nil, api == nil, audio.fullyClosed, callKit.released,
              let journal = try? PrivateWatchKeychain.journal(), let call = journal.callID,
              call.hasPrefix("live_"), let appearance = pairing.appearance,
              let (credentials, key) = try? Self.authorization(pairing),
              appearance.accountHash == PairedAppearance.hash(Data(credentials.accountID.utf8)),
              appearance.dotHash == PairedAppearance.hash(Data(journal.dotID.utf8)),
              diagnostics.interruptedUnusedPreparation() else { return }
        let id = UUID()
        recoveryTarget = (key, call)
        sessionID = id; diagnosticCall = id; busy = true; route = .edge
        preparedDial = true; reservationOutcome = "recovered_after_restart"
        timing = VoiceCallTiming(preparing: true); timing.mark("idle_recovery_start")
        DotHTTPDiagnostics.shared.reset(at: .now)
        end(reason: "cancel_prepare")
    }

    func updateCredentialPresence(_ stored: Bool) {
        credentialsStored = stored
        if !stored { resetVerification(reason: .noCredential) }
    }

    private static func authorization(_ pairing: CharacterPairing) throws -> (ChatGPTCredentials, VerificationKey) {
        guard let record = try PrivateWatchKeychain.record(), record.grant.owner == .watch,
              VoiceControl.pairingMatches(record.grant.pairing, pairing),
              let value = record.credential else { throw PrivateWatchError.setup }
        let credentials = try value.checked()
        return (credentials, VerificationKey(grant: record.grant, pairing: pairing,
                                             tokenHash: DotHTTPClient.sha256(Data(credentials.accessToken.utf8))))
    }

    func cancelPreflight() {
        renewPreflight?.cancel(); renewPreflight = nil
        preflight.invalidate(); offerPreflight.invalidate()
    }
    enum Invalidation: String { case noCredential = "no_credential", sync, handover, pendingRelease = "pending_release" }
    func resetVerification(reason: Invalidation) {
        allowNextPreparation = false
        cancelPreflight(); cancelContext(); threadHint = nil; hintState = reason.rawValue
        lastHintRequest = nil; hintRequestState = "not_requested"
        pushListener?.sender.finish(); pushListener = nil
        latestPushMS = nil; pushStatus = "reset"; phoneSync = "reset"; phoneSyncAt = nil
    }

    func phoneSyncFailed() {
        phoneSync = "sync_failed"; phoneSyncAt = Date()
        hintState = phoneSync
    }

    @discardableResult func acceptPhoneHint(_ target: DotVoiceVerification.Target?, for pairing: CharacterPairing) -> Bool {
        phoneSyncAt = Date()
        guard let target else { phoneSync = "no_hint_in_reply"; hintState = phoneSync; return false }
        guard !busy, let (_, key) = try? Self.authorization(pairing) else {
            phoneSync = busy ? "busy" : "authorization_changed"; hintState = phoneSync; return false
        }
        phoneSync = "accepted"; hintState = "phone_available"
        threadHint = VoiceThreadHint(key: key, target: Hint(target: target, origin: "phone"))
        return true
    }

    func acceptPush(_ push: PrivateWatchPush, for pairing: CharacterPairing) {
        guard latestPushMS.map({ push.issuedMS > $0 }) ?? true else { return }
        do {
            let (credentials, key) = try Self.authorization(pairing)
            let opened = try push.open(grant: key.grant, key: PrivateWatchKeychain.key(), credentials: credentials)
            guard !stopped || !busy, try PrivateWatchKeychain.journal() == nil else {
                pushStatus = "release_or_call_pending"; return
            }
            latestPushMS = push.issuedMS
            phoneSyncAt = Date(); phoneSync = "push_accepted"; hintState = "phone_available"
            threadHint = VoiceThreadHint(key: key, target: Hint(target: opened.target, origin: "phone_push"),
                                         at: ContinuousClock.now - opened.age)
            pushStatus = "cached"
            if let listener = pushListener, listener.key == key,
               case .enqueued = listener.sender.yield(opened.target) {
                pushStatus = "offered_during_lookup"
            }
        } catch PrivateWatchError.stale { pushStatus = "expired" }
        catch { pushStatus = "rejected" }
    }

    private func hint(for key: VerificationKey) -> Hint? {
        guard let stored = threadHint else { return nil }
        let now = ContinuousClock.now
        guard let target = stored.value(for: key, at: now) else {
            hintState = stored.status(for: key, at: now).rawValue
            threadHint = nil; return nil
        }
        return target
    }

    /// Race a single optional, encrypted, read-only hint against the Watch's
    /// existing primary GET. A phone reply can never replace the local grant.
    private func phoneHints(for key: VerificationKey) -> AsyncStream<Target>? {
        guard scene == "active", !Task.isCancelled,
              lastHintRequest.map({ $0.duration(to: .now) >= .seconds(15) }) ?? true else { return nil }
        let (stream, sender) = AsyncStream<Target>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let listenerID = UUID()
        pushListener = (key, listenerID, sender)
        let task = Task { [weak self] in
            defer {
                sender.finish()
                if self?.pushListener?.id == listenerID { self?.pushListener = nil }
            }
            guard let self else { return }
            if let hint = self.hint(for: key), hint.origin == "phone_push" {
                sender.yield(hint.target); return
            }
            let session = WCSession.default
            let limit = ContinuousClock.now.advanced(by: .seconds(1))
            while session.activationState != .activated && ContinuousClock.now < limit {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
            // A Watch message may wake the paired iOS app. Reachability is a
            // snapshot, so let the one bounded message attempt decide.
            guard !Task.isCancelled, session.activationState == .activated else {
                if !Task.isCancelled { self.hintRequestState = "unreachable" }
                return
            }
            do {
                guard try Self.authorization(key.pairing).1 == key else { return }
                let request = PrivateWatchMessage(.hintRequest, grant: key.grant)
                self.lastHintRequest = .now; self.hintRequestState = "requested"
                let reply = try await PrivateWatchChannel.send(request, timeout: .seconds(3))
                guard !Task.isCancelled, reply.kind == .hintReply, let encrypted = reply.hint else { return }
                let (current, checked) = try Self.authorization(key.pairing)
                guard checked == key else { return }
                let target = try encrypted.open(for: request, key: PrivateWatchKeychain.key(), credentials: current)
                self.hintRequestState = "received"
                sender.yield(target)
            } catch {
                if !Task.isCancelled { self.hintRequestState = "unavailable" }
            }
        }
        sender.onTermination = { @Sendable _ in task.cancel() }
        return stream
    }

    private var contextEnabled = false
    private struct ContextAttempt {
        let key: VerificationKey
        let target: DotVoiceVerification.ContextTarget
        let start: ContinuousClock.Instant
        let task: Task<Void, Never>
        var result: DotHTTPClient.ContextResult?
        var finished: ContinuousClock.Instant?
    }
    private var contextAttempt: ContextAttempt?
    private var contextAtDial: ContinuousClock.Instant?
    private var dialContextStart: ContinuousClock.Instant?
    private var identityRetry = "none"

    private func cancelContext() {
        contextAttempt?.task.cancel()
        contextAttempt = nil
    }

    private func warmRoom(_ verification: DotVoiceVerification, key: VerificationKey, foreground: Bool) {
        guard !Task.isCancelled, ContinuousClock.now < verification.preparationDeadline,
              foreground ? (contextEnabled && !busy && scene == "active") : (busy && !stopped && route == .edge),
              let (credentials, current) = try? Self.authorization(key.pairing), current == key else { return }
        do { guard try PrivateWatchKeychain.journal() == nil else { return } } catch { return }
        let now = ContinuousClock.now
        let target = DotVoiceVerification.ContextTarget(verification.dot)
        if let previous = contextAttempt, previous.key == key,
           previous.target == target, previous.start.duration(to: now) < .seconds(30) {
            if !foreground { dialContextStart = previous.start }
            return
        }
        cancelContext()
        if !foreground { dialContextStart = now }
        let task = Task { [weak self] in
            let client = DotHTTPClient(credentials: credentials, recordDiagnostics: false)
            let result = await client.prepareContext(for: verification)
            guard !Task.isCancelled, let self, self.contextAttempt?.start == now else { return }
            self.contextAttempt?.result = result
            self.contextAttempt?.finished = .now
        }
        contextAttempt = ContextAttempt(key: key, target: target,
                                        start: now, task: task)
    }

    private var contextReport: [String: Any] {
        guard let current = contextAttempt, current.start == dialContextStart,
              let tap = contextAtDial else { return ["outcome": "not_started"] }
        func ms(_ duration: Duration) -> Int {
            let c = duration.components
            return Int(c.seconds * 1000 + c.attoseconds / 1_000_000_000_000_000)
        }
        var report: [String: Any] = ["outcome": current.result?.outcome ?? "pending",
                                     "start_from_dial_ms": ms(tap.duration(to: current.start))]
        if let source = current.result?.source { report["source"] = source }
        if let status = current.result?.status { report["status"] = status }
        if let finished = current.finished {
            report["elapsed_ms"] = ms(current.start.duration(to: finished))
            report["finish_from_dial_ms"] = ms(tap.duration(to: finished))
        }
        return report
    }

    func updateScene(_ phase: ScenePhase, dimmed: Bool, eligiblePairing: CharacterPairing?, edge: Bool,
                     automatic: Bool, shortcutPending: Bool = false) {
        contextEnabled = edge && eligiblePairing != nil
        if (!busy || preconnecting) && (!contextEnabled || dimmed || phase != .active) { cancelContext() }
        switch phase {
        case .active: scene = dimmed ? "dimmed" : "active"
        case .inactive: scene = "inactive"
        case .background: scene = "background"
        @unknown default: scene = "unknown"
        }
        let enabled = automatic && edge
        if preconnecting {
            updatePreparationVisibility(eligiblePairing, allowed: edge && (!autoPrepared || enabled))
        }
        // A sleeping reservation still occupies this visit. Returning to the
        // foreground must not allocate another ticket behind the user's back.
        if scene == "background" || scene == "unknown" || !enabled {
            _ = autoPlan.update(enabled: enabled, foreground: false, eligible: false, busy: busy)
        }
        if cleaningUp {
            if scene == "background" { timing.mark("background_during_end") }
            if scene == "active" { timing.mark("foreground_during_end") }
        }
        guard !busy, phase == .active, !dimmed, !ReadmeDemo.enabled,
              let pairing = eligiblePairing else { cancelPreflight(); return }
        do {
            guard try PrivateWatchKeychain.journal() == nil else {
                cancelPreflight()
                // A phone update can launch the process while the display
                // sleeps. Only initiate orphan cleanup on a visible visit.
                recoverUnusedPreparation(pairing)
                return
            }
            let (credentials, key) = try Self.authorization(pairing)
            prepareRead(credentials: credentials, key: key)
            if autoPlan.update(enabled: enabled, foreground: true, eligible: !shortcutPending, busy: busy) {
                start(pairing: pairing, edge: true, prepareOnly: true, automatic: true)
            }
        } catch { cancelPreflight() }
    }

    private func updatePreparationVisibility(_ pairing: CharacterPairing?, allowed: Bool) {
        let now = ContinuousClock.now
        guard allowed, let pairing, let key = preparedKey,
              VoiceControl.pairingMatches(key.pairing, pairing),
              scene != "active" || (try? Self.authorization(key.pairing).1) == key else {
            reservationOutcome = "settings_changed"
            end(reason: "cancel_prepare"); return
        }
        guard let window = dialWindow else {
            // A previous release is still pending. No new ticket exists yet.
            if scene != "active" { end(reason: "cancel_prepare") }
            return
        }
        let visibility: VoiceDialWindow.Visibility
        switch scene {
        case "active": visibility = .active
        case "dimmed": visibility = .dimmed
        case "inactive": visibility = .inactive
        default: visibility = .background
        }
        let previous = window.visibility
        let ticketReady = window.serverDeadline != nil
        let receivingTicket = allocating || (!ticketReady && timing.milestones["allocate_done"] != nil)
        guard window.transition(to: visibility, eligible: true, allocating: receivingTicket, at: now) else {
            if visibility == .background { reservationOutcome = "left_foreground" }
            else if let until = window.inactiveUntil, now >= until { reservationOutcome = "inactive_timeout" }
            else { reservationOutcome = "ticket_expired"; wakeTicketState = "expired" }
            end(reason: "cancel_prepare"); return
        }
        guard previous != visibility else { return }
        if visibility == .active {
            inactiveExpiry?.cancel(); inactiveExpiry = nil
            if let currentHold {
                let d = currentHold.duration(to: now).components
                lastHoldMS = Int(d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000)
                visibilityResumes += 1
                timing.recordHold(from: currentHold, to: now)
                self.currentHold = nil
            }
            if ticketReady { wakeTicketState = "pending"; resumeVerification = "pending" }
        } else {
            maintenanceRead?.cancel()
            if currentHold == nil { currentHold = now }
            if ticketReady { timing.mark("inactive_ticket_held", at: now) }
            if visibility == .background { timing.mark("preparation_background", at: now) }
            else { timing.mark(visibility == .dimmed ? "preparation_dimmed" : "preparation_inactive", at: now) }
            if let until = window.inactiveUntil, inactiveExpiry == nil {
                inactiveExpiry = Task { [weak self, weak window] in
                    do { try await Task.sleep(until: until, clock: .continuous) } catch { return }
                    guard !Task.isCancelled, let self, let window, self.preconnecting,
                          self.dialWindow === window, window.inactiveUntil == until else { return }
                    self.reservationOutcome = "inactive_timeout"
                    self.end(reason: "cancel_prepare")
                }
            }
        }
        save()
    }

    private func prepareRead(credentials: ChatGPTCredentials, key: VerificationKey, renew: Bool = true) {
        let pairing = key.pairing
        let hint = hint(for: key)
        offerPreflight.prepare(key: key) { try LocalOffer() }
        preflight.prepare(key: key) { [weak self] in
            let http = DotHTTPClient(credentials: credentials, recordDiagnostics: false)
            let incoming = hint == nil ? await self?.phoneHints(for: key) : nil
            let read = try await Self.verifyDot(http: http, credentials: credentials, pairing: pairing, hint: hint,
                                                incoming: incoming)
            try Task.checkCancellation()
            await self?.warmRoom(read.verification, key: key, foreground: true)
            return read
        }
        // One bounded refresh for a user who leaves the dial screen open.
        // No recurring polling and no second automatic allocation.
        guard renew, renewPreflight == nil else { return }
        renewPreflight = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.renewPreflight = nil
            guard !self.busy, self.scene == "active",
                  let (current, valid) = try? Self.authorization(pairing), valid == key else { return }
            do { guard try PrivateWatchKeychain.journal() == nil else { return } } catch { return }
            self.prepareRead(credentials: current, key: valid, renew: false)
        }
    }

    init() {
        callKit.onOutgoingPerformed = { [weak self] in
            guard let self, self.busy, !self.stopped, self.timing.milestones["tap_call"] != nil else { return }
            self.timing.mark("callkit_performed")
            self.transportStart?.allow(.callPerformed)
        }
        callKit.onAudioActivated = { [weak self] in
            guard let self, self.busy, !self.stopped, self.timing.milestones["tap_call"] != nil else { return }
            self.timing.mark("callkit_did_activate")
            guard let pending = self.deferredUDP else { return }
            self.deferredUDP = nil
            guard self.sessionID == pending.id, self.link === pending.link else { return }
            do {
                guard try Self.authorization(pending.key.pairing).1 == pending.key else {
                    throw DotError.identityMismatch
                }
                guard ContinuousClock.now < pending.expires else { throw DotError.callNotActive }
                try self.startSocket(pending.link)
            } catch {
                self.failure = Self.failureCode(error)
                self.message = Self.edgeMessage(error)
                self.end(reason: self.failure ?? "connection_failed", preserveMessage: true)
            }
        }
        callKit.onDeactivated = { [weak self] in
            guard let self, self.busy else { return }
            self.timing.mark("callkit_deactivated")
        }
        callKit.onSystemEnd = { [weak self] in self?.end(reason: "system") }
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

    func dialPrepared(complicationAt: ContinuousClock.Instant? = nil) {
        let tap = ContinuousClock.now
        guard preconnecting, !stopped, scene == "active", let id = sessionID, let key = preparedKey else { return }
        guard (try? Self.authorization(key.pairing).1) == key,
              dialWindow?.confirm(at: tap) == true else { cancelPreparation(); return }
        reservationOutcome = "dialed"
        timing.mark("tap_call", at: tap)
        if let complicationAt {
            let d = complicationAt.duration(to: tap).components
            dialEntryMS = max(0, Int(d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000))
        }
        contextAtDial = tap; conversationStart = Date()
        let originalExpiry = dialWindow?.serverDeadline
        inactiveExpiry?.cancel(); inactiveExpiry = nil
        preconnecting = false; dialWindow = nil
        message = "正在呼叫 Dot…"
        // Invalidate the unused-ticket snapshot as soon as the tap is accepted.
        save()
        startMutedPreparation(id)
        if let gate = transportStart, let ticket = heldTicket, let api, let link, let originalExpiry {
            // This is the single consumer of the CallKit permit for a held
            // ticket. The existing identity GET can finish independently.
            earlySetup = Task { [weak self] in
                guard let self else { throw CancellationError() }
                let source = try await gate.wait()
                try self.checkRunning(id)
                self.transportStartSource = source.rawValue
                self.timing.mark("transport_permitted")
                guard try await api.activation(for: ticket, prepared: true) == .overlap else { return }
                try self.checkRunning(id)
                guard self.link === link, self.api === api, self.heldTicket == ticket,
                      try Self.authorization(key.pairing).1 == key,
                      let journal = try PrivateWatchKeychain.journal(), journal.callID == ticket.callID,
                      journal.dotID == ticket.dotID else { throw DotError.identityMismatch }
                self.timing.mark("prepared_transport_start")
                guard ContinuousClock.now < originalExpiry else { throw DotError.callNotActive }
                if !self.callKit.activated {
                    self.deferredUDP = (id, key, link, originalExpiry)
                    self.timing.mark("udp_awaiting_activation")
                }
                self.earlyLink = try self.startOriginalPeer(link, ticket: ticket)
            }
        }
    }

    /// Only a confirmed dial with existing recording permission can overlap
    /// transport with CallKit activation. Bootstrap still joins muted audio.
    private func startMutedPreparation(_ id: UUID) {
        if AVAudioApplication.shared.recordPermission == .granted {
            transportStart = VoiceTransportStart()
        }
        preparedAudio = Task { [weak self] in
            guard let self else { throw CancellationError() }
            try self.checkRunning(id)
            do {
                try await self.prepareAudio(id)
                try self.checkRunning(id)
                self.transportStart?.allow(.audioReady)
            }
            catch {
                if self.sessionID == id, !self.stopped {
                    self.failure = Self.failureCode(error)
                    self.message = Self.edgeMessage(error)
                    self.end(reason: self.failure ?? "audio_failed", preserveMessage: true)
                }
                throw error
            }
        }
    }

    func cancelPreparation() {
        if preconnecting { end(reason: "cancel_prepare") }
    }

    /// A background reservation must not lock the user out of sign-in or
    /// microphone diagnostics. Never terminate a dial or a connected call.
    func releaseIdleForUserAction() async -> Bool {
        if preconnecting {
            cancelPreparation()
            await cleanup?.value
        }
        return canSyncSignIn
    }

    func start(pairing: CharacterPairing?, complicationAt: ContinuousClock.Instant? = nil,
               edge: Bool, prepareOnly: Bool = false, automatic: Bool = false) {
        guard !busy, !ReadmeDemo.enabled, !prepareOnly || (edge && scene == "active") else { return }
        let tappedAt = ContinuousClock.now
        guard let pairing, pairing.appearance != nil else { message = "请在 iPhone 上刷新 Dot。"; return }
        let credentials: ChatGPTCredentials
        let key: VerificationKey
        let pendingRelease: Bool
        do {
            (credentials, key) = try Self.authorization(pairing)
            credentialsStored = true
            pendingRelease = try PrivateWatchKeychain.journal() != nil
        } catch {
            cancelPreflight(); message = "请在 iPhone 上打开 Dot 并连接手表。"; return
        }
        if automatic && (!prepareOnly || pendingRelease) { return }
        if pendingRelease { resetVerification(reason: .pendingRelease) }
        let preparingNextCall = automatic && autoPlan.afterCall
        autoPlan.didStart()
        allowNextPreparation = edge
        renewPreflight?.cancel(); renewPreflight = nil
        autoPrepared = automatic
        preparedKey = prepareOnly ? key : nil
        let window = prepareOnly ? VoiceDialWindow() : nil
        dialWindow = pendingRelease ? nil : window
        let hint = hint(for: key)
        dialHintState = hintState; dialSync = phoneSync
        dialSyncAt = phoneSyncAt?.ISO8601Format(.init(includingFractionalSeconds: true))
        dialEntryMS = complicationAt.map {
            let wait = $0.duration(to: tappedAt).components
            return max(0, Int(wait.seconds * 1000 + wait.attoseconds / 1_000_000_000_000_000))
        }
        identityMode = "pending"; identityTimings = [:]; identityHint = "none"; identityRetry = "none"
        contextAtDial = prepareOnly ? nil : tappedAt; dialContextStart = nil
        let ticket = preflight.take(key: key)
        preflightAtDial = preflight.status
        let offerTicket = offerPreflight.take(key: key)
        offerSource = "pending"; offerPreparationMS = nil
        identitySource = "pending"; sceneAtEnd = "unknown"; sceneAtStop = "unknown"; endSource = "none"
        route = edge ? .edge : .legacy
        preconnecting = prepareOnly; preparedDial = prepareOnly; stopOutcome = nil; bootstrapStartedAt = nil; readyInstant = nil
        media = VoiceMediaGate(live: edge)
        heldTicket = nil
        dropsAtTransport = nil; dropsAtAttach = nil
        overflowBeforeSession = 0; packetsBeforeSession = 0
        initialTicketMS = nil; wakeTicketMS = nil; wakeTicketState = "not_needed"; wakeTicketChecks = 0
        idleVerification = "not_needed"; resumeVerification = "not_needed"
        expiryVerification = "not_needed"
        transportStart = nil; transportStartSource = "serial"
        deferredUDP = nil
        stopPoolState = "not_started"
        visibilityResumes = 0; currentHold = nil; lastHoldMS = nil
        openingLevels = nil; openingOutput = nil
        reservationOutcome = prepareOnly ? "waiting" : "none"
        let id = UUID()
        sessionID = id; diagnosticCall = id; self.pairing = pairing
        busy = true; active = false; muted = false; stopped = false
        failure = nil; releaseFailure = nil; stoppedAt = "idle"; releaseAttempts = []
        timing = VoiceCallTiming(start: tappedAt, preparing: prepareOnly)
        timing.mark("credentials_ready")
        if automatic { timing.mark("auto_prepare_start", at: tappedAt) }
        if preparingNextCall { timing.mark("auto_prepare_after_call", at: tappedAt) }
        receivedPackets = 0; sentPackets = 0; eventCount = 0; inputEvents = 0; outputEvents = 0
        transportDiagnostics = [:]
        shutdownResult = "not_started"; goodbyeResult = "not_attempted"
        transcript = DotTranscriptCollector(); conversationID = UUID(); conversationStart = Date(); conversationEnd = nil
        transcriptDirty = false; transcriptSavedAt = .distantPast; eventTypes = [:]
        DotHTTPDiagnostics.shared.reset(at: tappedAt)
        jitterLostPackets = 0; jitterLatePackets = 0; jitterDuplicatePackets = 0; jitterOverflowDrops = 0; inboxDrops = 0; lateAudioTicks = 0
        audio = WatchVoiceAudio()
        // Keep per-step timings in memory; writing a JSON file on every
        // engine startup step serializes disk IO with audio initialization.
        audio.onStartupStep = { [weak self] in
            guard let self, let step = self.audio.startupSteps.last else { return }
            self.timing.mark("audio_" + step)
        }
        audio.onFirstPlayback = { [weak self] at in
            guard let self, self.sessionID == id, !self.stopped else { return }
            self.timing.mark("first_playback_completed", at: at)
        }
        let inbox = WatchVoiceInbox()
        self.inbox = inbox
        checkpoint("preparing", message: prepareOnly ? "" : "正在呼叫 Dot…")
        operation = Task { [weak self] in
            guard let self else { return }
            defer { ticket?.cancel(); offerTicket?.cancel(); self.operation = nil }
            // Recover a persisted, known call before allocating another one.
            // Never discard the journal merely to make the next call look fast.
            if pendingRelease && !self.stopped {
                self.checkpoint("previous_release", message: "正在结束上次通话…")
                do {
                    try await self.releaseServer(retryOnTimeout: true)
                    self.releaseAttempts.append("previous:" + (self.stopOutcome?.rawValue ?? "ok"))
                    self.stopOutcome = nil
                }
                catch {
                    self.releaseAttempts.append("previous:" + Self.failureCode(error))
                    guard !self.stopped else { return }
                    self.releaseFailure = Self.failureCode(error)
                    self.stopped = true
                    self.preconnecting = false
                    self.phase = "release_pending"
                    self.message = self.releaseMessage()
                    self.save()
                    return
                }
            }
            do {
                try self.checkRunning(id)
                if pendingRelease { self.dialWindow = window }
                self.checkpoint("preparing", message: self.preconnecting ? "" : "正在呼叫 Dot…")
                if let window, self.preconnecting {
                    try await window.awaitVisible()
                    try self.checkRunning(id)
                }
                let http = DotHTTPClient(credentials: credentials)
                // Read-only discovery and thread verification can run alongside
                // the system call, muted audio setup and CPU-only certificate.
                // Preparation reserves only an unused ticket.
                // CallKit, audio and UDP all wait for the dial tap.
                async let verifiedDot = self.dialVerification(id: id, key: key, ticket: ticket, tappedAt: tappedAt,
                                                               http: http, credentials: credentials, hint: hint)
                let linkTask = Task.detached(priority: .userInitiated) {
                    try await OfferPreflight.resolve(offerTicket, tappedAt: tappedAt) { try LocalOffer() }
                }
                defer { linkTask.cancel() }

                // Allow a fresh Edge ticket to start warming while CallKit is
                // starting. Keep the first permission prompt on the serial path.
                let parallelDial = edge && !prepareOnly && AVAudioApplication.shared.recordPermission == .granted
                if parallelDial {
                    self.timing.mark("direct_audio_overlap")
                    self.startMutedPreparation(id)
                } else if !prepareOnly { try await self.prepareAudio(id) }
                self.checkpoint("certificate", message: "正在建立安全连接…")
                let prepared = try await linkTask.value
                let link = prepared.value.link
                self.offerSource = prepared.source
                self.offerPreparationMS = prepared.value.preparationMS
                self.timing.mark("certificate_ready")
                try self.checkRunning(id)
                self.link = link
                link.setHandlers(audio: { @Sendable packet in inbox.audio(packet) },
                                 event: { @Sendable data in inbox.event(data) })
                self.checkpoint("signaling", message: "正在连接 Dot…")
                let verified = try await verifiedDot
                try self.checkRunning(id)
                if let window, self.preconnecting {
                    try await window.awaitVisible()
                    try self.checkRunning(id)
                }
                let read: Read
                // An OS prompt or a dimmed display can outlive a read-ahead.
                if (ticket?.expired == true && verified.source != "fallback") || .now >= verified.value.verification.preparationDeadline {
                    self.identitySource = "expired"
                    read = try await Self.verifyDot(http: http, credentials: credentials, pairing: pairing, hint: hint)
                } else {
                    self.identitySource = verified.source
                    read = verified.value
                }
                if let window, self.preconnecting {
                    try await window.awaitVisible(until: read.verification.preparationDeadline)
                    try self.checkRunning(id)
                }
                // A read-ahead never grants permission to allocate. Recheck the
                // current keychain grant even after joining an in-flight read.
                guard try Self.authorization(pairing).1 == key else { throw DotError.identityMismatch }
                let verification = read.verification
                self.identityHint = read.origin
                let dot = verification.dot
                self.identityMode = verification.mode
                self.identityTimings = verification.timings(tappedAt: tappedAt).merging(read.network) { measured, _ in measured }
                self.threadHint = VoiceThreadHint(key: key, target: Hint(target: Target(dot), origin: "watch"))
                self.hintState = "watch_available"
                self.timing.mark("identity_verified")
                if edge { self.warmRoom(verification, key: key, foreground: false) }
                try self.checkRunning(id)
                let api = DotVoiceAPI(http: http, stopPolicy: self.stopPolicy)
                self.api = api
                self.apiCredentialHash = key.tokenHash
                try PrivateWatchKeychain.saveJournal(WatchCallJournal(dotID: dot.dotID, callID: nil))
                self.timing.mark("allocate_start")
                var initial = try await self.allocate(api, dot: dot) {
                    try await api.create(dot: dot, offerSDP: prepared.value.sdp, route: edge ? .edge : .legacy)
                }
                self.timing.mark("allocate_done")
                try self.checkRunning(id)
                if edge {
                    // A tap before allocation completes already owns a fresh
                    // ticket. Only a ticket held for a later tap needs refresh.
                    let heldForTap = self.preconnecting
                    let alternate = heldForTap ? Task.detached(priority: .userInitiated) { try LocalOffer() } : nil
                    defer { alternate?.cancel() }
                    var verifiedUntil = verification.preparationDeadline
                    if let window {
                        (initial, verifiedUntil) = try await self.awaitPreparedDial(
                            id, window: window, api: api, initial: initial, key: key,
                            verification: verification, credentials: credentials, http: http)
                    }
                    if window != nil || parallelDial {
                        try self.checkRunning(id)
                        guard let preparedAudio = self.preparedAudio,
                              try Self.authorization(pairing).1 == key else { throw DotError.identityMismatch }
                        // CallKit is already preparing muted audio after the tap.
                        // Recheck an aged identity concurrently with that work.
                        if .now >= verifiedUntil {
                            verifiedUntil = try await self.recheckReservation(id, key: key, dot: dot, credentials: credentials,
                                                                              http: http, waiting: false)
                        }
                        if let setup = self.earlySetup {
                            try await setup.value
                            try self.checkRunning(id)
                            self.earlySetup = nil
                            self.transportStart = nil
                        } else if let start = self.transportStart {
                            let source = try await start.wait()
                            self.transportStartSource = source.rawValue
                            self.timing.mark("transport_permitted")
                            self.transportStart = nil
                        } else {
                            try await preparedAudio.value
                            self.preparedAudio = nil
                        }
                        self.preparedKey = nil
                        self.heldTicket = nil
                    }
                    try self.checkRunning(id)
                    guard try Self.authorization(pairing).1 == key else { throw DotError.identityMismatch }
                    if .now >= verifiedUntil {
                        // A long system permission dialog can outlast verification.
                        _ = try await self.recheckReservation(id, key: key, dot: dot, credentials: credentials,
                                                              http: http, waiting: false)
                    }
                    let selected = try await self.connectLive(id, api: api, dot: dot, key: key, initial: initial,
                                                              original: link, inbox: inbox, alternate: alternate)
                    self.checkpoint("edge_session", message: "等待 Dot 会话确认…")
                    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
                    while !self.media.canSend {
                        try self.checkRunning(id)
                        guard selected.healthy else { throw WatchVoiceFailure.transport }
                        guard .now < deadline else {
                            throw self.timing.milestones["session_warmed_received"] == nil
                                ? EdgeFailure.warmTimeout : EdgeFailure.startTimeout
                        }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    try self.checkRunning(id)
                    guard try Self.authorization(pairing).1 == key else { throw DotError.identityMismatch }
                    self.timing.mark("edge_session_ready")
                } else {
                    try link.accept(initial.answerSDP)
                    self.checkpoint("transport", message: "正在连接音频…")
                    self.timing.mark("attach_start")
                    try await withThrowingTaskGroup(of: (VoiceMediaGate.Step, ContinuousClock.Instant).self) { group in
                        group.addTask { [initial] in try await api.attach(initial); return (.attached, .now) }
                        group.addTask { try await link.connect(); return (.transport, .now) }
                        for try await (step, instant) in group {
                            try self.checkRunning(id)
                            self.media.complete(step)
                            switch step {
                            case .attached:
                                self.timing.mark("attach_done", at: instant)
                                self.dropsAtAttach = inbox.droppedPackets
                            case .transport:
                                self.timing.mark("transport_ready", at: instant)
                                self.dropsAtTransport = inbox.droppedPackets
                                guard link.healthy else { throw WatchVoiceFailure.transport }
                                self.startStreaming(id)
                            }
                        }
                    }
                    try self.checkRunning(id)
                }
                guard self.media.canSend, self.link?.healthy == true else { throw WatchVoiceFailure.transport }
                try self.audio.enable(muted: self.muted)
                self.active = true
                self.callKit.connected()
                let ready = ContinuousClock.now
                self.readyInstant = ready
                self.timing.mark("voice_ready", at: ready)
                if edge {
                    self.stopPoolState = "scheduled"
                    self.stopPoolTask = Task { [weak self] in
                        let outcome = await http.maintainStopPool()
                        guard !Task.isCancelled, let self, self.sessionID == id, self.active else { return }
                        self.stopPoolState = outcome
                        self.stopPoolTask = nil
                    }
                }
                self.checkpoint("active", message: self.muted ? "麦克风已静音" : "正在听")
            } catch {
                if !self.stopped {
                    if error is CancellationError, self.preconnecting {
                        if self.reservationOutcome == "waiting" { self.reservationOutcome = "expired" }
                        self.message = ""
                        self.end(reason: "cancel_prepare", preserveMessage: true)
                        return
                    }
                    if self.preconnecting && self.reservationOutcome == "waiting" { self.reservationOutcome = "failed" }
                    self.failure = Self.failureCode(error)
                    self.message = edge ? Self.edgeMessage(error) : Self.safeMessage(error)
                    self.end(reason: self.failure ?? "connection_failed", preserveMessage: true)
                }
            }
        }
    }

    private func recheckReservation(_ id: UUID, key: VerificationKey, dot: DotIdentity,
                                    credentials: ChatGPTCredentials, http: DotHTTPClient,
                                    waiting: Bool) async throws -> ContinuousClock.Instant {
        let began = ContinuousClock.now
        timing.mark(waiting ? "waiting_recheck_start" : "edge_recheck_start")
        let latest = try await Self.verifyDot(http: http, credentials: credentials,
                                              pairing: key.pairing, hint: hint(for: key))
        try checkRunning(id)
        guard Target(latest.verification.dot) == Target(dot),
              latest.verification.dot.voicePreference == dot.voicePreference,
              try Self.authorization(key.pairing).1 == key else { throw DotError.identityMismatch }
        timing.mark(waiting ? "waiting_recheck_done" : "edge_recheck_done")
        if !preconnecting {
            timing.mark("dial_identity_start", at: began)
            timing.mark("dial_identity_done")
        }
        return latest.verification.preparationDeadline
    }

    /// Keep one unactivated reservation until the server deadline. A wake
    /// validates the owned ticket without a POST that could replace it.
    private func awaitPreparedDial(_ id: UUID, window: VoiceDialWindow, api: DotVoiceAPI,
                                   initial: DotVoiceConnection, key: VerificationKey,
                                   verification: DotVoiceVerification, credentials: ChatGPTCredentials,
                                   http: DotHTTPClient) async throws -> (DotVoiceConnection, ContinuousClock.Instant) {
        var verifiedUntil = verification.preparationDeadline
        let plan = try await api.waitingTicket(for: initial)
        try checkRunning(id)
        initialTicketMS = plan.remainingMS
        inactiveExpiry?.cancel(); inactiveExpiry = nil
        window.holdTicket(until: plan.expires)
        if preconnecting {
            heldTicket = initial
            timing.mark("edge_prepared")
            if window.visibility != .active { timing.mark("inactive_ticket_held") }
            checkpoint("edge_prepared", message: "")
        }
        var checkedWake = 0
        while true {
            let event: VoiceDialWindow.Action
            do {
                event = try await window.next(expires: plan.expires,
                                              recheckAt: VoiceDialWindow.recheckTime(verifiedUntil: verifiedUntil),
                                              followUpAt: idleVerification == "prefetched" ? verifiedUntil : nil)
                try checkRunning(id)
            } catch is CancellationError {
                if preconnecting && !stopped { reservationOutcome = "ticket_expired" }
                throw CancellationError()
            }
            let dialing: Bool
            if case .dial = event { dialing = true } else { dialing = false }
            guard dialing || (preconnecting && window.visibility == .active) else { continue }
            guard try Self.authorization(key.pairing).1 == key else { throw DotError.identityMismatch }

            // A tap can win the race against the queued resume notification.
            // It must still pass the ticket check and join or redo the GET.
            if window.wakeCount != checkedWake {
                guard dialing || event == .resumeRecheck else { continue }
                let wake = window.wakeCount
                verifiedUntil = .now
                wakeTicketChecks += 1
                timing.mark("wake_ticket_start")
                guard let journal = try PrivateWatchKeychain.journal(),
                      journal.callID == initial.callID, journal.dotID == verification.dot.dotID else {
                    wakeTicketState = "owner_changed"
                    throw DotError.identityMismatch
                }
                let current: DotVoiceAPI.WaitingTicket
                do { current = try await api.waitingTicket(for: initial) }
                catch {
                    wakeTicketState = error is CancellationError ? "expired" : "invalid"
                    if preconnecting { reservationOutcome = "ticket_" + wakeTicketState }
                    throw error
                }
                try checkRunning(id)
                guard window.wakeCount == wake, window.visibility == .active else { continue }
                window.holdTicket(until: current.expires)
                checkedWake = wake
                wakeTicketMS = current.remainingMS
                wakeTicketState = "valid"
                timing.mark("wake_ticket_done")
                if !preconnecting { resumeVerification = "at_dial" }
            }
            if dialing { return (initial, verifiedUntil) }
            guard preconnecting, event != .renew else { continue }
            let resumed = event == .resumeRecheck
            let expiry = event == .expiryRecheck
            if !resumed && ContinuousClock.now + .seconds(4) >= plan.expires {
                timing.mark("identity_maintenance_skipped")
                continue
            }
            let label = expiry ? "expiry_identity_" : (resumed ? "resume_identity_" : "idle_identity_")
            func progress(_ status: String, _ step: String) {
                if expiry { expiryVerification = status }
                else if resumed { resumeVerification = status }
                else { idleVerification = status }
                timing.mark(label + step)
            }
            progress("in_flight", "start")
            let read = Task {
                try Task.checkCancellation()
                return try await self.recheckReservation(id, key: key, dot: verification.dot,
                                                          credentials: credentials, http: http, waiting: true)
            }
            maintenanceRead = read
            defer { maintenanceRead = nil }
            do {
                let deadline = try await read.value
                try checkRunning(id)
                guard !read.isCancelled, checkedWake == window.wakeCount else {
                    progress("paused", "paused")
                    continue
                }
                verifiedUntil = deadline
                progress(preconnecting ? "prefetched" : "joined", "done")
            } catch where read.isCancelled {
                try checkRunning(id)
                progress("paused", "paused")
            } catch where DotVoiceVerification.retryableRead(error) || (error as? URLError)?.code == .notConnectedToInternet {
                try checkRunning(id)
                if error as? DotError == .timeout { timing.mark(label + "timeout") }
                progress("transient_failure", "unavailable")
            } catch {
                progress(stopped ? "cancelled" : "rejected", "aborted")
                throw error
            }
            if preconnecting { save() }
        }
    }

    /// Only negotiate the transport. No application messages, streaming or
    /// microphone traffic until connectLive has joined all authorization work.
    private func startOriginalPeer(_ link: DirectWatchLink, ticket: DotVoiceConnection) throws
        -> Task<ContinuousClock.Instant, Error> {
        // Prepare the peer while identity verification runs. Only start
        // the socket when CallKit has activated this call's audio session.
        try link.accept(ticket.answerSDP, deferDatagrams: true)
        if deferredUDP == nil { try startSocket(link) }
        return Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            try await link.connect()
            return .now
        }
    }

    private func startSocket(_ peer: DirectWatchLink) throws {
        guard !stopped, self.link === peer, timing.milestones["tap_call"] != nil else {
            throw WatchVoiceFailure.stopped
        }
        guard VoiceTransportStart.canStartUDP(performed: timing.milestones["callkit_performed"] != nil,
                                              audioActive: callKit.activated, stopped: stopped) else {
            throw WatchVoiceFailure.callkit
        }
        let instant = try peer.startDatagrams()
        timing.mark("udp_socket_start", at: instant)
        timing.mark("edge_activate_start", at: instant)
    }

    /// Only the chosen peer may submit bootstrap. Await the allocating POST
    /// even if the user hangs up, so its final STOP target is always journaled.
    private func connectLive(_ id: UUID, api: DotVoiceAPI, dot: DotIdentity, key: VerificationKey,
                             initial: DotVoiceConnection, original: DirectWatchLink, inbox: WatchVoiceInbox,
                             alternate: Task<LocalOffer, Error>?) async throws -> DirectWatchLink {
        func checkGrant() throws {
            try checkRunning(id)
            guard try Self.authorization(key.pairing).1 == key else { throw DotError.identityMismatch }
        }
        let plan = try await api.activation(for: initial, prepared: alternate != nil)
        try checkGrant()
        checkpoint("transport", message: "正在连接音频…")
        var selected = original, selectedInbox = inbox
        var pending = earlyLink
        earlyLink = nil
        defer { pending?.cancel() }
        let call: DotVoiceConnection
        if plan == .direct {
            timing.mark("edge_fresh_ticket")
            call = initial
        } else {
            // If the remaining lifetime crossed the refresh-first threshold
            // during verification, the original peer already owns its answer.
            let backup = plan == .overlap || pending != nil ? try await alternate?.value : nil
            try checkGrant()
            guard pending == nil || backup != nil else { throw DotError.invalidResponse }
            if let backup {
                guard backup.link !== original else { throw DotError.invalidResponse }
                timing.mark("edge_overlap_start")
                if pending == nil {
                    if !callKit.activated, let preparedAudio {
                        try await preparedAudio.value
                        try checkGrant()
                    }
                    pending = try startOriginalPeer(original, ticket: initial)
                }
            } else { timing.mark("edge_refresh_first") }
            timing.mark("edge_refresh_start")
            call = try await allocate(api, dot: dot) { try await api.refresh(initial, replacementOffer: backup?.sdp) }
            timing.mark("edge_refresh_done")
            try checkGrant()
            if call.callID != initial.callID {
                timing.mark("edge_ticket_replaced")
                deferredUDP = nil
                if let backup {
                    pending?.cancel(); pending = nil
                    inbox.close(); original.close()
                    let replacement = WatchVoiceInbox()
                    selectedInbox = replacement; self.inbox = replacement
                    selected = backup.link; self.link = selected
                    selected.setHandlers(audio: { replacement.audio($0) }, event: { replacement.event($0) })
                }
            } else { backup?.link.close() }
        }
        try checkGrant()
        let ready: ContinuousClock.Instant
        if let pending {
            ready = try await withTaskCancellationHandler { try await pending.value } onCancel: { pending.cancel() }
        } else {
            if !callKit.activated, let preparedAudio {
                try await preparedAudio.value
                try checkGrant()
            }
            try selected.accept(call.answerSDP, deferDatagrams: true)
            try startSocket(selected)
            if selected !== original { timing.mark("edge_replacement_start") }
            try await selected.connect()
            ready = .now
        }
        timing.mark("transport_ready", at: ready)
        // A performed CallKit action authorizes connection setup, never
        // media. A failed or cancelled audio start must leave the ticket
        // owned for STOP and must not submit an activation frame.
        if let preparedAudio {
            try await preparedAudio.value
            self.preparedAudio = nil
        }
        try checkGrant()
        let bootstrap = try await api.takeBootstrap(for: call, direct: plan == .direct)
        try checkGrant()
        guard selected.healthy, self.link === selected else { throw WatchVoiceFailure.transport }
        timing.mark("audio_transport_joined")
        dropsAtTransport = selectedInbox.droppedPackets
        media.complete(.transport)
        let started = ContinuousClock.now
        bootstrapStartedAt = started
        timing.mark("edge_bootstrap_start", at: started)
        do { try selected.sendBootstrap(bootstrap) }
        catch { throw EdgeFailure.send }
        media.submittedBootstrap(for: call.callID)
        timing.mark("edge_bootstrap_sent")
        startStreaming(id)
        return selected
    }

    private func prepareAudio(_ id: UUID) async throws {
        timing.mark("callkit_start")
        try await callKit.start()
        timing.mark("callkit_ready")
        try checkRunning(id)
        checkpoint("audio_preparing", message: "正在准备音频…")
        try await audio.prepare(systemSession: true)
        try checkRunning(id)
        try audio.startMuted()
        timing.mark("audio_ready_muted")
    }

    /// Do not cancel a POST or lose a returned STOP target on a late hangup.
    private func allocate(_ api: DotVoiceAPI, dot: DotIdentity,
                          request: () async throws -> DotVoiceConnection) async throws -> DotVoiceConnection {
        allocating = true
        defer { allocating = false }
        do {
            let call = try await request()
            try PrivateWatchKeychain.saveJournal(WatchCallJournal(dotID: dot.dotID, callID: call.callID))
            return call
        } catch {
            if let known = await api.ownedConnection {
                try PrivateWatchKeychain.saveJournal(WatchCallJournal(dotID: dot.dotID, callID: known.callID))
            } else if !(await api.allocationNeedsReconciliation) {
                try PrivateWatchKeychain.saveJournal(nil)
            }
            throw error
        }
    }

    private func dialVerification(id: UUID, key: VerificationKey, ticket: Preflight.Ticket?,
                                  tappedAt: ContinuousClock.Instant, http: DotHTTPClient,
                                  credentials: ChatGPTCredentials, hint: Hint?) async throws -> (value: Read, source: String) {
        timing.mark("identity_wait_start")
        let result: (value: Read, source: String)
        if let ticket {
            result = try await Preflight.resolve(ticket, tappedAt: tappedAt, retryIf: DotVoiceVerification.retryableRead) {
                try await self.retryRead(id, key: key, http: http, credentials: credentials, hint: hint, from: "preflight_retry")
            }
        } else {
            do {
                let read = try await Self.verifyDot(http: http, credentials: credentials, pairing: key.pairing, hint: hint)
                result = (read, "live")
            } catch where DotVoiceVerification.retryableRead(error) {
                let read = try await retryRead(id, key: key, http: http, credentials: credentials, hint: hint, from: "live_retry")
                result = (read, "fallback")
            }
        }
        timing.mark("identity_read_done")
        return result
    }

    private func retryRead(_ id: UUID, key: VerificationKey, http: DotHTTPClient, credentials: ChatGPTCredentials,
                           hint: Hint?, from source: String) async throws -> Read {
        if preconnecting, let window = dialWindow { try await window.awaitVisible() }
        try checkRunning(id)
        guard try Self.authorization(key.pairing).1 == key else { throw DotError.identityMismatch }
        identityRetry = source
        timing.mark("identity_retry_start")
        return try await Self.verifyDot(http: http.freshReadClient(), credentials: credentials, pairing: key.pairing, hint: hint)
    }

    private nonisolated static func verifyDot(http: DotHTTPClient, credentials: ChatGPTCredentials,
                                             pairing: CharacterPairing, hint: Hint?,
                                             incoming: AsyncStream<Target>? = nil) async throws -> Read {
        guard let appearance = pairing.appearance,
              appearance.accountHash == PairedAppearance.hash(Data(credentials.accountID.utf8)) else {
            throw DotError.identityMismatch
        }
        let verified = try await DotVoiceVerification.boundedRead {
            try await DotVoiceVerification.run(hint: hint?.target, incoming: incoming) {
                let dot = try await http.discover()
                guard appearance.dotHash == PairedAppearance.hash(Data(dot.dotID.utf8)) else {
                    throw DotError.identityMismatch
                }
                return dot
            } verify: { target in
                try await http.verifyThread(target)
            }
        }
        return Read(verification: verified, network: http.verificationTimings,
                    origin: verified.mode.hasPrefix("phone_") ? "phone" : (hint?.origin ?? "none"))
    }

    func verifyPairing(_ current: CharacterPairing?) {
        guard let pairing, busy, !stopped else { return }
        guard let current, VoiceControl.pairingMatches(pairing, current) else { end(reason: "pairing_changed"); return }
    }

    func toggleMute() {
        guard active else { return }
        muted.toggle(); audio.setMuted(muted)
        message = muted ? "麦克风已静音" : "正在听"
    }

    /// Silencio pedido desde la pantalla de llamada del sistema.
    private func applyMute(_ value: Bool) {
        guard busy, !stopped, muted != value else { return }
        muted = value
        guard active else { return } // Preserve system mute while attaching.
        audio.setMuted(value)
        message = value ? "麦克风已静音" : "正在听"
    }

    func receive(_ request: VoiceControl, reply: VoiceControlReply) async {
        // Legacy phone-signaled commands cannot activate a standalone microphone.
        reply.send(request.reply(.failed, error: .invalidMessage))
    }

    /// watchOS may suspend the process immediately after a wrist drop. Hold
    /// the system's synchronous activity block on its own queue only, through
    /// the final archive write. Expiration may be delivered a second time.
    private func protectRelease(_ id: UUID) -> DispatchSemaphore {
        let finished = DispatchSemaphore(value: 0)
        timing.mark("release_activity_requested")
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Confirm voice connection release") { [weak self] expired in
            if expired { finished.signal() }
            Task { @MainActor [weak self] in
                guard let self, self.sessionID == id, self.cleaningUp else { return }
                self.timing.mark(expired ? "release_activity_expired" : "release_activity_started")
                self.save()
            }
            if !expired { _ = finished.wait(timeout: .now() + .seconds(35)) }
        }
        return finished
    }

    func end(reason: String = "user", preserveMessage: Bool = false) {
        guard let id = sessionID, cleanup == nil else { return }
        // Late route/system notifications must not trigger another STOP.
        let retrying = stopped
        guard !retrying || reason == "retry" || reason == "handover" else { return }
        let endRequested = ContinuousClock.now
        timing.mark("tap_end", at: endRequested)
        cleaningUp = true
        let needsServerRelease = api != nil || allocating || retrying || recoveryTarget != nil
        let protectCall = needsServerRelease && timing.milestones["voice_ready"] != nil && !releasingUnusedTicket
        let idleActivity = needsServerRelease && releasingUnusedTicket ? protectRelease(id) : nil
        if preconnecting && reservationOutcome == "waiting" {
            reservationOutcome = reason == "cancel_prepare" ? "cancelled" : "interrupted"
        }
        preconnecting = false
        inactiveExpiry?.cancel(); inactiveExpiry = nil
        maintenanceRead?.cancel(); maintenanceRead = nil
        dialWindow?.cancel(); dialWindow = nil
        transportStart?.cancel(); transportStart = nil
        earlySetup?.cancel(); earlySetup = nil
        earlyLink?.cancel(); earlyLink = nil
        deferredUDP = nil
        heldTicket = nil
        if let stopPoolTask {
            stopPoolTask.cancel()
            self.stopPoolTask = nil
            stopPoolState = "cancelled_at_end"
        }
        preparedAudio?.cancel(); preparedKey = nil
        if !retrying {
            sceneAtEnd = scene
            endSource = reason == "user" ? "app" : (reason == "system" ? "system" : "other")
        }
        if !preserveMessage {
            if unusedPreparation { message = "" }
            else if !locallyEnded { message = "正在关闭本地音频…" }
        }
        // Cancel read-only work, attach and transport waits; never cancel the
        // allocation request before its call ID has been safely journaled.
        callKit.cancelStart()
        if !allocating { operation?.cancel() }
        let (startedStop, hangup, pendingEngine) = stopLocal(reason: reason)
        if !preserveMessage && localIOSilenced && !unusedPreparation { message = "等待服务器确认挂断…" }
        // Never delay closing the microphone or dispatching a live STOP
        // while acquiring execution time for its reply.
        let releaseActivity = protectCall ? protectRelease(id) : idleActivity
        cleanup = Task { [weak self] in
            guard let self else { releaseActivity?.signal(); return }
            defer {
                self.cleanup = nil; self.cleaningUp = false
                let wasRecovering = self.recoveryTarget != nil
                if wasRecovering && !self.busy { self.recoveryTarget = nil; self.diagnosticCall = nil }
                self.onReleaseFinished?(wasRecovering)
                if let releaseActivity {
                    self.diagnostics.afterPendingWrites { releaseActivity.signal() }
                }
            }
            // CallKit termination no longer waits for signaling/creation to
            // finish. Its own pending start transaction is coordinated inside
            // WatchCallKit. The server stop follows the allocation response if
            // one is in flight and runs concurrently with system termination.
            let systemEnd = Task(priority: .userInitiated) { @MainActor in
                self.timing.mark("system_end_start")
                let released = await self.callKit.finish()
                self.timing.mark("system_end_done")
                if released { self.timing.mark("system_end_confirmed") }
                return released
            }
            let transportEnd = Task { @MainActor in
                guard let hangup else { return }
                let report = await hangup.value
                guard self.sessionID == id else { return }
                self.timing.mark("transport_end_start", at: report.start)
                if let at = report.byeQueued { self.timing.mark("rtcp_bye_queued", at: at) }
                if let at = report.shutdownStarted { self.timing.mark("sctp_shutdown_started", at: at) }
                self.timing.mark("transport_end_done", at: report.finished ?? report.start)
                self.shutdownResult = report.result.rawValue
                self.goodbyeResult = report.byeRejected ? "rejected" : (report.byeQueued == nil ? "skipped" : "queued")
                self.save()
            }
            // Stop the player and tap synchronously, then let CallKit start
            // ending the call before the potentially slow engine teardown.
            if pendingEngine {
                await Task.yield()
                if self.audio.releaseEngine(onStep: { self.timing.mark($0) }) {
                    self.timing.mark("local_audio_closed")
                }
                self.timing.mark("local_audio_close_returned")
            }
            // Let the system end request start before synchronous history I/O.
            if !retrying && !self.releasingUnusedTicket {
                await Task.yield()
                self.storeConversation(final: true)
            }
            await self.operation?.value
            _ = await self.preparedAudio?.result
            self.preparedAudio = nil
            let localAudioReleased = self.audio.fullyClosed || self.audio.close()
            if localAudioReleased {
                self.timing.mark("local_audio_closed")
                if !preserveMessage && !self.unusedPreparation { self.message = "等待服务器确认挂断…" }
            }
            if self.sceneAtStop == "unknown" { self.sceneAtStop = self.scene }
            self.timing.mark("server_stop_start")
            if self.releasingUnusedTicket && startedStop == nil { self.save() }
            // The notice never cancels, retries or acknowledges a STOP.
            let slowNotice = Task { @MainActor [weak self] in
                guard let self, !self.unusedPreparation, localAudioReleased,
                      self.timing.milestones["voice_ready"] != nil else { return }
                do { try await Task.sleep(until: endRequested + .seconds(3), clock: .continuous) } catch { return }
                guard !Task.isCancelled, self.sessionID == id, self.cleaningUp else { return }
                self.timing.mark("server_confirmation_delayed")
                if !preserveMessage { self.message = "服务器仍在确认，无需重复挂断" }
                self.save()
            }
            var serverReleased = false
            do {
                try await self.releaseServer(retryOnTimeout: !retrying, startedStop: startedStop)
                self.releaseAttempts.append(self.stopOutcome == .acknowledged ? "ok" : (self.stopOutcome?.rawValue ?? "not_allocated"))
                self.releaseFailure = nil
                serverReleased = true
                if self.stopOutcome == .acknowledged { self.timing.mark("server_stop_confirmed") }
                if self.stopOutcome == .routeMissing { self.timing.mark("server_route_missing") }
            } catch {
                self.releaseFailure = Self.failureCode(error)
                self.releaseAttempts.append(Self.failureCode(error))
            }
            slowNotice.cancel()
            self.timing.mark("server_stop_done")
            if serverReleased && !preserveMessage && !self.unusedPreparation {
                self.message = self.stopOutcome == .acknowledged ? "服务器已确认，正在收尾…" : "正在结束系统通话…"
            }
            if self.releasingUnusedTicket { self.save() }
            if self.releaseAttempts.count > 16 { self.releaseAttempts.removeFirst(self.releaseAttempts.count - 16) }
            let systemReleased = await systemEnd.value
            await transportEnd.value
            guard self.sessionID == id else { return }
            if localAudioReleased && systemReleased && serverReleased {
                // SwiftUI re-evaluates opt-in, visibility, pairing and the
                // empty journal when busy becomes false. Never dial here.
                if self.allowNextPreparation && !retrying && !preserveMessage {
                    self.autoPlan.didFinish(connected: self.timing.milestones["voice_ready"] != nil,
                                             acknowledged: self.stopOutcome == .acknowledged,
                                             userEnded: reason == "user" || reason == "system")
                    if self.autoPlan.afterCall { self.timing.mark("next_preparation_eligible") }
                }
                self.allowNextPreparation = false
                self.sessionID = nil; self.pairing = nil; self.busy = false
                self.phase = "idle"
                self.timing.mark("cleanup_done")
                if self.stopOutcome == .acknowledged { self.timing.mark("end_confirmed") }
                if !preserveMessage {
                    if self.unusedPreparation {
                        self.message = ""
                    } else {
                        self.message = self.stopOutcome == .routeMissing ? "本地已关闭，服务器未找到通话" : "通话已结束"
                    }
                }
            } else {
                // Keep the known call ID / uncertain-allocation journal, and make
                // the distinction between local hangup and acknowledged release.
                self.phase = "release_pending"
                if self.unusedPreparation {
                    self.message = self.releaseMessage()
                } else if !localAudioReleased || !systemReleased {
                    self.message = "系统还没确认挂断，请重试。"
                } else {
                    self.message = self.releaseMessage()
                }
            }
            self.save()
        }
    }

    private func releaseMessage() -> String {
        if unusedPreparation {
            if releaseFailure == "http_401" { return "请重新登录后再试。" }
            return "上次连接尚未关闭，请重试。"
        }
        if let journal = try? PrivateWatchKeychain.journal(), journal.callID == nil {
            return "本机通话已结束，但上次分配结果不明。请保留诊断，确认服务端会话后再拨打。"
        }
        if releaseFailure == "http_401" {
            return "请重新登录并连接手表，再重试挂断。"
        }
        return "音频已关闭，服务器还没确认挂断。"
    }

    private typealias RunningStop = Task<ContinuousClock.Instant, Error>

    private func stopLocal(reason: String) -> (RunningStop?, Task<LinkHangup, Never>?, Bool) {
        // A cancelled idle wait can join teardown after its known STOP has
        // started. A pending allocation must finish journaling its final ID.
        let idleRelease = !stopped && releasingUnusedTicket && timing.canReleaseIdleTicket(allocating: allocating)
        let canOverlap = active && operation == nil && !stopped && !allocating
        var startedStop: RunningStop?
        var hangup: Task<LinkHangup, Never>?
        if !stopped { stoppedAt = phase }
        stopped = true; active = false; level = 0
        media.close()
        // MainActor has gated both directions. No new packets can be sent or
        // scheduled. Measure the actual end of queued playback independently.
        stream?.cancel(); stream = nil
        if conversationEnd == nil { conversationEnd = Date() }
        if let first = inbox?.firstPacket { timing.mark("first_authenticated_rtp", at: first) }
        inboxDrops = inbox?.droppedPackets ?? inboxDrops
        inbox?.close(); inbox = nil
        let closingLink = link
        link = nil
        if let closingLink { transportDiagnostics = closingLink.diagnostics }
        audio.stopIO(onCaptureClosed: {
            // Match an explicit End on the app or system UI. A timeout,
            // remote close or unused ticket is never a user hangup.
            if route == .edge, reason == "user" || reason == "system" || reason == "phone_ended",
               timing.milestones["edge_bootstrap_sent"] != nil, let closingLink {
                do {
                    try closingLink.sendUserHangup()
                    timing.mark("edge_hangup_sent")
                } catch { timing.mark("edge_hangup_failed") }
                if !canOverlap {
                    shutdownResult = "pending"
                    hangup = Task.detached(priority: .userInitiated) { await closingLink.finishHangup() }
                }
            }
            guard canOverlap || idleRelease, let api else { return }
            if idleRelease { timing.mark("idle_stop_dispatched") }
            sceneAtStop = scene
            timing.mark("server_stop_start")
            // A slow removeTap/stop on the main actor must not delay dispatch
            // of the journaled STOP. Cleanup still requires all three releases.
            let duration = timing.elapsed("tap_end", from: "voice_ready")
            startedStop = Task.detached(priority: .userInitiated) {
                guard let call = await api.ownedConnection else { throw DotError.callNotActive }
                try await api.stop(call, retryOnTimeout: true, durationMS: duration)
                return .now
            }
            if canOverlap, let closingLink {
                shutdownResult = "pending"
                hangup = Task.detached(priority: .userInitiated) { await closingLink.finishHangup() }
            }
        }, onStep: { timing.mark($0) })
        if canOverlap {
            timing.mark("parallel_system_end")
        } else {
            let closed = audio.releaseEngine(onStep: { timing.mark($0) })
            timing.mark("local_audio_close_returned")
            if closed { timing.mark("local_audio_closed") }
        }
        if hangup == nil, let closingLink {
            shutdownResult = "immediate"
            closingLink.close()
            timing.mark("transport_end_done")
        }
        phase = "stopping"
        if !["user", "system", "phone_ended", "retry", "handover", "cancel_prepare", "remote_end"].contains(reason) { failure = reason }
        save()
        return (startedStop, hangup, canOverlap)
    }

    private func startStreaming(_ id: UUID) {
        guard stream == nil, let link, let inbox else { return }
        stream = Task { [weak self] in
            var jitter = OpusJitterBuffer(), tick = 0
            var next = ContinuousClock.now
            while !Task.isCancelled {
                guard let self, self.media.canReceive, !self.stopped, self.sessionID == id else { break }
                let now = ContinuousClock.now
                if next.duration(to: now) > .milliseconds(10) { self.lateAudioTicks += 1 }
                // Retain the 20 ms cadence rather than adding scheduling drift
                // each cycle. Long suspension cannot cause an unbounded catch-up.
                if next.duration(to: now) > .milliseconds(60) { next = now }
                next = next.advanced(by: .milliseconds(20))
                do {
                    guard link.healthy else { throw WatchVoiceFailure.transport }
                    let (packets, events) = inbox.drain()
                    if self.receivedPackets == 0, let first = inbox.firstPacket {
                        self.timing.mark("first_authenticated_rtp", at: first)
                    }
                    if self.active, self.timing.milestones["first_packet_after_ready"] == nil,
                       let ready = self.readyInstant, let first = packets.first(where: { $0.1 >= ready }) {
                        self.timing.mark("first_packet_after_ready", at: first.1)
                    }
                    self.receivedPackets += packets.count; self.eventCount += events.count
                    for (packet, received) in packets {
                        jitter.insert(sequence: packet.sequence, payload: packet.payload, at: received)
                    }
                    if self.route == .edge && !self.media.canSend {
                        self.overflowBeforeSession = jitter.overflowDrops
                        self.packetsBeforeSession += packets.count
                    }
                    for (data, received) in events {
                        if self.activity(data, received: received) { jitter.reset() }
                        if self.stopped { break }
                    }
                    guard !self.stopped else { break }
                    // Drain in sequence during activation. No Edge playback until both
                    // IDs match and the grant has been rechecked on the main actor.
                    let edge = self.route == .edge
                    let allowed = !edge || (self.active && self.media.canSend)
                    for _ in 0..<12 {
                        // During normal playback, preserve the original short
                        // scheduling horizon instead of building a second queue.
                        if allowed && self.audio.opening.queuedFrames + self.audio.queuedPlaybackFrames >= 5_760 { break }
                        guard let packet = jitter.popTimed(at: now) else { break }
                        try self.audio.decodeIncoming(packet.payload, received: packet.received, edge: edge, authorized: allowed)
                    }
                    if allowed {
                        for _ in 0..<12 {
                            guard self.audio.queuedPlaybackFrames < 5_760, self.audio.opening.queuedFrames > 0 else { break }
                            let first = self.audio.playedFrames == 0
                            try self.audio.scheduleNext(authorized: allowed)
                            if first, self.audio.playedFrames > 0 {
                                self.timing.mark("first_playback_scheduled")
                                if !self.active { self.message = "已收到语音，麦克风暂未开启…" }
                            }
                        }
                    }
                    self.jitterLostPackets = jitter.lostPackets
                    self.jitterLatePackets = jitter.latePackets
                    self.jitterDuplicatePackets = jitter.duplicatePackets
                    self.jitterOverflowDrops = jitter.overflowDrops
                    self.inboxDrops = inbox.droppedPackets
                    if self.active && self.media.canSend {
                        for packet in try self.audio.outgoing() {
                            try link.sendOpus(packet)
                            if !self.muted {
                                self.timing.mark("first_mic_packet")
                                self.audio.checkSent(packet)
                                if self.audio.micSignal.signalFrames > 0 { self.timing.mark("first_mic_signal_packet") }
                            }
                            self.sentPackets += 1
                        }
                    }
                    tick += 1
                    if tick % 5 == 0 {
                        self.level = self.audio.level
                        if self.active && self.media.canSend { self.checkOpening(at: now) }
                    }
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

    /// Take a single snapshot before a later reply or a user prompt obscures
    /// the opening silence. Keep processing audio, including silent packets.
    private func checkOpening(at now: ContinuousClock.Instant) {
        guard let readyInstant, readyInstant.duration(to: now) >= .seconds(4) else { return }
        if openingOutput != nil {
            if message == Self.quietPrompt, audio.firstSignalScheduled != nil || audio.micSignal.signalFrames > 0 {
                message = "正在听"
            }
            return
        }
        let output = audio.outputState
        openingOutput = output; openingLevels = audio.audioLevels
        timing.mark("opening_audio_checked", at: now)
        guard message == "正在听", output.suggestSpeaking(
            muted: muted, hasMicPacket: timing.milestones["first_mic_packet"] != nil,
            inputActivity: audio.micSignal.signalFrames > 0 || timing.milestones["first_input_activity_event"] != nil
        ) else { return }
        message = Self.quietPrompt
        timing.mark("quiet_prompt_shown", at: now)
    }

    private func releaseServer(retryOnTimeout: Bool, startedStop: RunningStop? = nil) async throws {
        let owned = await api?.ownedConnection
        if let api, startedStop != nil || owned != nil {
            do {
                if let startedStop {
                    let response = try await startedStop.value
                    timing.mark("server_reply", at: response)
                } else if let call = owned {
                    try await api.stop(call, retryOnTimeout: retryOnTimeout,
                                       durationMS: timing.elapsed("tap_end", from: "voice_ready"))
                }
                stopOutcome = await api.stopOutcome
            } catch DotError.http(401) {
                guard let call = await api.ownedConnection else { throw DotError.http(401) }
                // A renewed token must also be usable to release the old call.
                guard let credentials = try PrivateWatchKeychain.record()?.credential?.checked(),
                      DotHTTPClient.sha256(Data(credentials.accessToken.utf8)) != apiCredentialHash else {
                    throw DotError.http(401)
                }
                let renewed = DotVoiceAPI(http: DotHTTPClient(credentials: credentials), stopPolicy: stopPolicy)
                try await renewed.stopRecovered(dotID: call.dotID, callID: call.callID)
                stopOutcome = await renewed.stopOutcome
            }
        } else if let journal = try PrivateWatchKeychain.journal() {
            guard let callID = journal.callID,
                  let credentials = try PrivateWatchKeychain.record()?.credential?.checked() else { throw PrivateWatchError.release }
            if let target = recoveryTarget {
                guard target.callID == callID, try Self.authorization(target.key.pairing).1 == target.key,
                      target.key.pairing.appearance?.dotHash == PairedAppearance.hash(Data(journal.dotID.utf8))
                else { throw DotError.identityMismatch }
            }
            let recovered = DotVoiceAPI(http: DotHTTPClient(credentials: credentials), stopPolicy: stopPolicy)
            try await recovered.stopRecovered(dotID: journal.dotID, callID: callID, retryOnTimeout: retryOnTimeout)
            stopOutcome = await recovered.stopOutcome
        }
        if let api, await api.allocationNeedsReconciliation {
            // The known target has already been stopped, but a lost replacement
            // must not turn into permission to allocate again after a restart.
            if let journal = try PrivateWatchKeychain.journal(), journal.callID != nil {
                try PrivateWatchKeychain.saveJournal(WatchCallJournal(dotID: journal.dotID, callID: nil))
            }
            throw PrivateWatchError.release
        }
        if let target = recoveryTarget {
            guard let current = try PrivateWatchKeychain.journal(), current.callID == target.callID,
                  target.key.pairing.appearance?.dotHash == PairedAppearance.hash(Data(current.dotID.utf8))
            else { throw DotError.identityMismatch }
        }
        try PrivateWatchKeychain.saveJournal(nil)
        api = nil; apiCredentialHash = nil
    }

    /// Called before granting phone/CarPlay permission or deleting a token.
    func releaseForHandover() async throws {
        resetVerification(reason: .handover)
        if sessionID == nil, try PrivateWatchKeychain.journal() != nil {
            // Journal-only recovery is not a new outgoing call.
            diagnosticCall = nil
            sessionID = UUID(); busy = true
        }
        if busy { end(reason: "handover"); await cleanup?.value }
        guard !busy, audio.fullyClosed, callKit.released, try PrivateWatchKeychain.journal() == nil else { throw PrivateWatchError.release }
    }

    private func activity(_ data: Data, received: ContinuousClock.Instant) -> Bool {
        guard let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { countEvent("no_json"); return false }
        guard let type = value["type"] as? String else { countEvent("sin_tipo"); return false }
        if let bootstrapStartedAt, received >= bootstrapStartedAt {
            timing.mark("first_event_after_bootstrap", at: received)
        }
        if route == .edge && ["session.warmed", "session.started", "application.event", "session.closed"].contains(type) {
            // While the HTTP refresh is pending a peer can already be warm,
            // but a queued start from before our own bootstrap cannot authorize it.
            if type == "session.started", let bootstrapStartedAt, received < bootstrapStartedAt {
                eventTypes["edge_start_before_bootstrap", default: 0] += 1
                return false
            }
            let signal = media.receive(value)
            if signal == .other && type == "application.event" {
                timing.mark("first_other_application_event", at: received)
                eventTypes["other_application_event", default: 0] += 1
            } else { eventTypes[signal.rawValue, default: 0] += 1 }
            switch signal {
            case .warmed: timing.mark("session_warmed_received", at: received)
            case .started:
                link?.finishActivation(at: received)
                timing.mark("session_started_received", at: received)
                timing.mark("session_started_handled")
            case .attached: timing.mark("edge_thread_attached", at: received)
            case .closed:
                timing.mark("session_closed_received", at: received)
                if active { end(reason: "remote_end") }
                else {
                    message = "Dot 在接通前结束了会话。"
                    end(reason: "edge_closed_early", preserveMessage: true)
                }
            case .invalidSession, .changed, .rejected, .mismatch:
                timing.mark("edge_activation_failed", at: received)
                message = signal == .mismatch ? "通话编号不一致，已停止连接。" : "Dot 未接受本次连接，请重新呼叫。"
                end(reason: signal.rawValue, preserveMessage: true)
            case .missingID, .other: break
            }
            return false
        }
        countEvent(type)
        // Only fixed categories leave the event handler. Do not retain arbitrary
        // event names, text, payloads or server-generated identifiers.
        if type == "session.ready" { timing.mark("session_ready_received", at: received) }
        if let label = VoiceMediaGate.audioMilestone(for: type) { timing.mark(label, at: received) }
        if type == "session.created" { timing.mark("session_created_received", at: received) }
        if type == "session.context.appended" { timing.mark("session_context_received", at: received) }
        if type == "session.started" { timing.mark("session_started_received", at: received) }
        switch type {
        case "input_transcript.added", "conversation.item.input_audio_transcription.completed":
            timing.mark("first_input_transcript", at: received)
        case "output_transcript.added", "response.audio_transcript.delta", "response.output_audio_transcript.delta":
            timing.mark("first_output_transcript", at: received)
        case "turn.created", "response.created": timing.mark("first_response_event", at: received)
        default: break
        }
        if transcript.consume(value) { transcriptDirty = true; storeConversation() }
        if !active {
            if type == "error" { end(reason: "service_error") }
            return false
        }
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
        // Event names come from the network. Never archive arbitrary keys or values.
        switch name {
        case "no_json", "sin_tipo", "error", "turn.created", "turn.delta", "turn.done", "session.usage.updated", "session.started", "session.closed", "session.created",
             "session.context.appended", "session.ready", "response.created", "response.done",
             "input_transcript.added", "output_transcript.added", "input_audio_buffer.speech_started",
             "input_audio_buffer.committed", "conversation.item.input_audio_transcription.delta",
             "conversation.item.input_audio_transcription.completed", "response.audio_transcript.delta",
             "response.audio_transcript.done", "response.output_audio_transcript.delta", "response.output_audio_transcript.done",
             "response.text.delta", "response.text.done", "response.output_text.delta", "response.output_text.done":
            eventTypes[name, default: 0] += 1
        default: eventTypes["other", default: 0] += 1
        }
    }
    /// Guarda la conversación como mucho cada 5 s durante la llamada y siempre al colgar.
    private func storeConversation(final: Bool = false) {
        guard transcriptDirty || final else { return }
        guard final || Date().timeIntervalSince(transcriptSavedAt) >= 5 else { return }
        let lines = transcript.lines
        guard !lines.isEmpty else { return }
        WatchCallHistory.shared.save(DotConversation(id: conversationID, startedAt: conversationStart, endedAt: final ? conversationEnd : nil, lines: lines))
        transcriptDirty = false; transcriptSavedAt = Date()
    }
    private func checkRunning(_ id: UUID) throws {
        try Task.checkCancellation()
        guard !stopped, sessionID == id else { throw WatchVoiceFailure.stopped }
    }
    private func checkpoint(_ phase: String, message: String) { self.phase = phase; self.message = message; save() }
    private func save() {
        guard let diagnosticCall else { return }
        let transport = link?.diagnostics ?? transportDiagnostics
        let wire = transport["wire"] as? [String: Any]
        let udp = wire?["udp_startup"] as? [String: Any] ?? [:]
        if let at = audio.opening.firstEarlySignal { timing.mark("early_signal_packet_received", at: at) }
        if let at = audio.firstSignalReceived { timing.mark("first_signal_packet_received", at: at) }
        if let at = audio.firstSignalDecoded { timing.mark("first_signal_decoded", at: at) }
        if let at = audio.firstSignalScheduled { timing.mark("first_signal_scheduled", at: at) }
        if let at = audio.firstSignalPlayed { timing.mark("first_playback_signal_completed", at: at) }
        let report: [String: Any] = [
            "schema": 6, "started_at": conversationStart.ISO8601Format(.init(includingFractionalSeconds: true)),
            "activation_ms": timing.activationWindow, "audio_levels": audio.audioLevels,
            "opening_audio_levels": openingLevels ?? [:], "opening_output": openingOutput?.rawValue ?? "unchecked",
            "output_state": audio.outputState.rawValue,
            "context_prepare": contextReport, "identity_retry": identityRetry,
            "edge_attachment_observed": timing.milestones["edge_thread_attached"] != nil,
            "startup_silence_skipped_frames": audio.opening.leadingSilence.skippedFrames,
            "post_enable_leading_silence_frames": audio.opening.silentAfterEnableFrames,
            "pre_enable_decoded_frames": audio.opening.beforeFrames,
            "pre_enable_signal_frames": audio.opening.beforeSignal.signalFrames,
            "opening_trimmed_tail_frames": audio.opening.trimmedTailFrames,
            "opening_discarded_frames": audio.opening.discardedFrames,
            "opening_discarded_signal_frames": audio.opening.discardedSignalFrames,
            "first_signal_queue_frames": audio.firstSignalQueueFrames as Any? ?? NSNull(),
            "mic_signal_frames": audio.micSignal.signalFrames, "playback_signal_frames": audio.playbackSignal.signalFrames,
            "playback_queue_dropped_frames": audio.droppedPlaybackFrames,
            "rtp_before_session": packetsBeforeSession, "jitter_overflow_before_session": overflowBeforeSession,
            "voice_route": route.rawValue, "explicit_prepare": preparedDial && !autoPrepared,
            "automatic_prepare": autoPrepared, "preflight_at_start": preflightAtDial,
            "dial_during_prepare": preparedDial && timing.milestones["tap_call"] != nil && timing.milestones["edge_prepared"] == nil,
            "stop_pool": stopPoolState, "stop_pool_strategy": "short_gap_head",
            "ticket_remaining_ms": initialTicketMS as Any? ?? NSNull(),
            "renewed_remaining_ms": NSNull(), "waiting_renewal": "not_needed",
            "reservation_outcome": reservationOutcome, "ticket_policy": "server_expiry",
            "wake_ticket_check": wakeTicketState, "wake_ticket_checks": wakeTicketChecks,
            "wake_ticket_remaining_ms": wakeTicketMS as Any? ?? NSNull(),
            "idle_identity_check": idleVerification, "resume_identity_check": resumeVerification,
            "expiry_identity_check": expiryVerification, "transport_start_source": transportStartSource,
            "udp_start_policy": "after_audio_activation",
            "udp_timings_ms": timing.udpTimings(udp),
            "dial_overlap_ms": timing.dialOverlapTimings,
            "preparation_holds_ms": timing.holds, "hangup_timings_ms": timing.hangupTimings,
            "preparation_resume_count": visibilityResumes, "last_hold_ms": lastHoldMS as Any? ?? NSNull(),
            "opening_timings_ms": timing.openingTimings,
            "sent_after_ready_packets": sentPackets,
            "lead_in_before_enable": audio.startupLeadIn.report, "lead_in_after_enable": audio.connectedLeadIn.report,
            "stop_outcome": stopOutcome?.rawValue ?? "none",
            "identity_source": identitySource, "identity_mode": identityMode,
            "identity_hint": identityHint, "identity_timing": identityTimings,
            "phone_push": pushStatus,
            "foreground_hint": hintRequestState, "hint_at_dial": dialHintState, "phone_hint_sync": dialSync,
            "phone_hint_sync_at": dialSyncAt as Any? ?? NSNull(),
            "complication_entry_ms": dialEntryMS as Any? ?? NSNull(),
            "local_offer_source": offerSource, "local_offer_ms": offerPreparationMS as Any? ?? NSNull(),
            "end_source": endSource,
            "scene_at_end": sceneAtEnd, "scene_at_stop": sceneAtStop, "scene": scene,
            "latency_milestones_ms": timing.milestones, "audio_startup_steps": audio.startupSteps,
            "phase": phase, "stopped_at_phase": stoppedAt, "active": active, "muted": muted,
            "build": "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"))",
            "updated_at": ISO8601DateFormatter().string(from: Date()), "failure": (failure ?? releaseFailure) as Any? ?? NSNull(),
            "release_failure": releaseFailure as Any? ?? NSNull(),
            "captured_frames": audio.capturedFrames, "scheduled_playback_frames": audio.playedFrames,
            "received_rtp_packets": receivedPackets, "sent_rtp_packets": sentPackets, "data_events": eventCount,
            "capture_sample_rate": audio.captureSampleRate, "resampled_frames": audio.resampledFrames, "encoded_frames": audio.encodedFrames,
            "dropped_capture_frames": audio.droppedCaptureFrames, "dropped_resampled_frames": audio.droppedResampledFrames,
            "playback_empty_refills": audio.emptyPlaybackRefills, "late_audio_ticks": lateAudioTicks,
            "inbox_drops_at_transport": dropsAtTransport as Any? ?? NSNull(),
            "inbox_drops_at_attach": dropsAtAttach as Any? ?? NSNull(),
            "inbox_dropped_packets": inboxDrops, "jitter_missing_packets": jitterLostPackets,
            "jitter_late_packets": jitterLatePackets, "jitter_duplicate_packets": jitterDuplicatePackets, "jitter_overflow_drops": jitterOverflowDrops,
            "input_transcript_events": inputEvents, "output_transcript_events": outputEvents,
            "event_types": eventTypes, "transcript_lines": transcript.lines.count,
            "audio_released": audio.fullyClosed, "credentials_stored": credentialsStored,
            "session_owner": "watch", "phone_heartbeat_required": false, "audio_file_written": false,
            "transport": transport,
            "transport_shutdown": shutdownResult, "rtcp_bye": goodbyeResult,
            "readiness_window_ms": timing.readinessWindow,
            "http": DotHTTPDiagnostics.shared.snapshot, "release_attempts": releaseAttempts,
            "callkit": callKit.diagnostics]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: .sortedKeys) {
            if recoveryTarget != nil { diagnostics.savePreparationRecovery(data); return }
            if preparedDial { diagnostics.savePreparation(data, for: diagnosticCall) }
            if timing.milestones["tap_call"] != nil { diagnostics.save(data, for: diagnosticCall) }
        }
    }
    private enum EdgeFailure: String, Error {
        case send = "edge_bootstrap_send_failed", warmTimeout = "edge_warm_timeout", startTimeout = "edge_start_timeout"
    }

    private static func edgeMessage(_ error: Error) -> String {
        if let error = error as? EdgeFailure {
            switch error {
            case .send: return "未能发送 Dot 激活请求。"
            case .warmTimeout: return "未收到 Dot 预热确认，麦克风未开启。"
            case .startTimeout: return "Dot 已预热，未确认接通，麦克风未开启。"
            }
        }
        if case .http(let status) = error as? DotError, status != 401 {
            return "Edge 请求返回 \(status)，可切回旧模式。"
        }
        if error as? DotError == .invalidResponse || error is LinkError { return "Edge 连接未成功，可切回旧模式。" }
        return safeMessage(error)
    }

    private static func safeMessage(_ error: Error) -> String {
        if error as? DotError == .timeout { return "核对 Dot 超时，请稍后重新呼叫。" }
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
        if error as? DotError == .timeout { return "identity_timeout" }
        if let failure = error as? EdgeFailure { return failure.rawValue }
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
    var onDeactivated: (() -> Void)?
    var onOutgoingPerformed: (() -> Void)?
    var onAudioActivated: (() -> Void)?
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
    var activated: Bool { callID != nil && audioActive && !startCancelled && !ending }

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
        onOutgoingPerformed?()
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
        if activated { onAudioActivated?() }
        if !startCancelled, !ending, let waiter = activationWaiter { activationWaiter = nil; waiter.resume() }
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        audioActive = false; steps.append("did_deactivate"); onDeactivated?()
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
