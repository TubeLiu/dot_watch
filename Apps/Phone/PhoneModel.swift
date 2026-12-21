import SwiftUI
import AVFAudio
import DotCore
import DotAuth
import DotCompanion

extension PhoneModel: CarPlaySessionOwner {
    var microphoneGranted: Bool { AVAudioApplication.shared.recordPermission == .granted }
}

@MainActor final class PhoneModel: ObservableObject {
    static let shared = PhoneModel()
    @Published private(set) var state: DotSessionState = .idle
    @Published private(set) var character: UIImage?
    @Published private(set) var configured = false
    @Published private(set) var identity: OpenAIIdentity?
    @Published private(set) var busy = false
    @Published private(set) var level = 0.0
    private var carPlayDisplayConnected = false
    private var carPlayTemplateAccepted: Bool?
    var diagnosticsURL: URL { URL.documentsDirectory.appendingPathComponent("diagnostics.json") }
    var buildLabel: String { "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"))" }

    func recordCarPlayDisplay(connected: Bool, templateAccepted: Bool? = nil) {
        carPlayDisplayConnected = connected
        carPlayTemplateAccepted = templateAccepted
        saveDiagnostics()
    }
    @Published private(set) var activity = "已就绪"
    @Published private(set) var watchStatus = "手表待配对"
    @Published var message: String?
    private var http: DotHTTPClient?
    private var dot: DotIdentity?
    private var coordinator: DotSessionCoordinator?
    private var cache: CharacterCache?
    private var observers: [NSObjectProtocol] = []
    private var inputEvents = 0
    private var outputEvents = 0
    private var setupStep = "not_started"
    private var setupFailure: String?
    private var privateCredentialsCached = false
    private var watchHintStatus = "no_request_this_launch"
    private var watchHintAt: Date?
    private var watchPushStatus = "not_started"
    private var watchPushAt: Date?
    private var watchContextStatus = "not_started"
    private var watchContextAt: Date?
    private var watchContextTask: Task<Void, Never>?
    #if PERSONAL_DIAGNOSTICS
    private var watchContextTarget: DotVoiceVerification.ContextTarget?
    #endif
    private var watchVerifiedAt: Date?
    private var watchSyncJoinedRefresh = false
    private let signInPresenter = OpenAISignInPresenter()
    private let watchBridge = PhoneCharacterBridge()
    #if PERSONAL_DIAGNOSTICS
    private var watchMedia: RemoteWatchMedia?
    private var refreshingForWatch = false
    private var recoveringHint = false
    private var verifiedForWatch: (tokenHash: String, accountHash: String, until: ContinuousClock.Instant)?
    #endif

    private init() {
        if ReadmeDemo.enabled {
            character = UIImage(named: "ReadmeDemoDot")
            configured = true
            message = "模拟器预览 · 演示头像"
            watchStatus = "演示模式 · 未连接账号"
            return
        }
        watchBridge.onStatus = { [weak self] in self?.watchStatus = $0 }
        #if PERSONAL_DIAGNOSTICS
        watchBridge.onVoiceControl = { [weak self] request, reply in
            Task { @MainActor in await self?.receiveWatchControl(request, reply: reply) }
        }
        watchBridge.onHintPublication = { [weak self] status in
            self?.watchPushStatus = status
            self?.watchPushAt = Date()
            self?.saveDiagnostics()
        }
        watchBridge.onPrivateWatchControl = { [weak self] request, reply in
            Task { @MainActor in
                guard let self else { reply.send(PrivateWatchMessage(.failed, requestID: request.requestID, error: .setup)); return }
                await self.receivePrivateWatchControl(request, reply: reply)
            }
        }
        #endif
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let began = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
            if began { Task { @MainActor in self?.end() } }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let removed = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            if removed { Task { @MainActor in self?.end() } }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.end() }
        })
    }

    func load() async {
        guard !ReadmeDemo.enabled else { return }
        guard !busy, state == .idle else { return }
        busy = true
        #if PERSONAL_DIAGNOSTICS
        refreshingForWatch = true
        defer { refreshingForWatch = false }
        verifiedForWatch = nil; watchVerifiedAt = nil
        watchPushStatus = "verifying"; watchPushAt = nil
        #endif
        setupStep = "credential_import"
        setupFailure = nil
        defer { busy = false; saveDiagnostics() }
        do {
            try CredentialStore.importPairedSessionIfPresent()
            if let configuration = PublicSignInConfiguration.current {
                identity = try IdentityStore.read(configuration: configuration)
            }
            #if PERSONAL_DIAGNOSTICS
            guard let credentials = try CredentialStore.read() else {
                privateCredentialsCached = false
                try watchBridge.clear()
                message = browserSetupAvailable ? "请在 Safari 中登录自己的 ChatGPT 账号，再连接 Dot。" : "请连接 Mac 完成登录。"
                return
            }
            privateCredentialsCached = true
            let cache = try CharacterCache(accountID: credentials.accountID)
            self.cache = cache
            if let data = cache.load() { character = UIImage(data: data) }
            syncCharacter(cache)
            let http = DotHTTPClient(credentials: credentials)
            setupStep = "dot_discovery"
            let selected = try await http.discoverForPhoneSetup()
            setupStep = "conversation_verification"
            let verified = try await DotVoiceVerification.run(hint: nil) { selected } verify: { target in
                try await DotVoiceVerification.boundedRead { try await http.verifyThread(target) }
            }
            let dot = verified.dot
            watchVerifiedAt = Date()
            verifiedForWatch = (DotHTTPClient.sha256(Data(credentials.accessToken.utf8)),
                                PairedAppearance.hash(Data(credentials.accountID.utf8)),
                                .now.advanced(by: .seconds(300)))
            self.http = http
            self.dot = dot
            publishVerifiedHint(verified, credentials: credentials, http: http)
            let coordinator = DotSessionCoordinator(signaling: DotVoiceAPI(http: http))
            coordinator.onChange = { [weak self] value in
                self?.state = value
                if value == .idle { self?.activity = "已就绪"; self?.level = 0 }
                #if PERSONAL_DIAGNOSTICS
                if value == .idle { self?.watchMedia = nil }
                #endif
                self?.saveDiagnostics()
            }
            coordinator.onError = { [weak self] in self?.message = $0 }
            self.coordinator = coordinator
            configured = true
            message = nil
            if cache.pairedCharacter()?.0.dotHash != DotHTTPClient.sha256(Data(dot.dotID.utf8)) {
                try watchBridge.clear()
            }
            // Preserve only this Dot's last valid cached artwork if refresh fails.
            character = cache.load(dot: dot).flatMap(UIImage.init(data:))
            do {
                setupStep = "appearance_refresh"
                if let snapshot = dot.snapshot {
                    let data = try await http.snapshot(snapshot)
                    guard let image = UIImage(data: data) else { throw DotError.invalidResponse }
                    try cache.save(data, dot: dot, expectedHash: snapshot.sha256, version: snapshot.version)
                    character = image
                } else if character == nil {
                    guard let icon = UIImage(named: "ReadmeDemoDot") else { throw DotError.invalidResponse }
                    let size = CGSize(width: 160, height: 160)
                    let image = UIGraphicsImageRenderer(size: size).image { _ in
                        icon.draw(in: CGRect(origin: .zero, size: size))
                    }
                    guard let data = image.pngData() else { throw DotError.invalidResponse }
                    let hash = DotHTTPClient.sha256(data)
                    try cache.save(data, dot: dot, expectedHash: hash, version: hash)
                    character = image
                    message = "已连接 Dot，正在显示备用头像。"
                }
                syncCharacter(cache)
            } catch { setupFailure = safeFailure(error); message = "已连接 Dot，暂时无法刷新头像。" }
            setupStep = "ready"
            #else
            configured = false
            character = nil
            try CharacterCache.clearAll()
            try watchBridge.clear()
            message = identity == nil ? "请先连接你的 OpenAI 账号。" : "已登录，正在等待 OpenAI 开通 Dot 访问权限。"
            #endif
        } catch {
            setupFailure = safeFailure(error)
            configured = false
            dot = nil
            coordinator = nil
            if (error as? DotError) == .http(401) {
                message = browserSetupAvailable ? "登录已过期，请通过 Safari 重新登录。" : "登录已过期，请先在 Mac 上重新登录，再连接此 iPhone。"
            } else {
                message = (error as? DotError)?.description ?? "设置未完成，请重新连接。"
            }
        }
    }

    var signInAvailable: Bool { PublicSignInConfiguration.current != nil }
    var browserSetupAvailable: Bool {
        #if PERSONAL_DIAGNOSTICS
        Bundle.main.object(forInfoDictionaryKey: "DotPrivateBrowserSetup") as? Bool == true
        #else
        false
        #endif
    }

    func consumePrivateTransferIfPresent() async {
        guard !ReadmeDemo.enabled else { return }
        guard CredentialStore.privateTransferPending else { return }
        await load()
    }
    var personalBuild: Bool {
        #if PERSONAL_DIAGNOSTICS
        true
        #else
        false
        #endif
    }

    func signIn() async {
        guard state == .idle, !busy, let configuration = PublicSignInConfiguration.current else { return }
        busy = true
        defer { busy = false }
        do {
            let identity = try await signInPresenter.signIn(configuration: configuration)
            try IdentityStore.save(identity)
            self.identity = identity
            message = "已登录，正在等待 OpenAI 开通 Dot 访问权限。"
        } catch {
            message = (error as? SignInError) == .denied ? "已取消登录。" : "未能登录 OpenAI，请重试。"
        }
    }

    func start(_ surface: DotSurface) async {
        guard configured, !busy, let dot, let coordinator else { return }
        if surface == .carPlay {
            guard AVAudioApplication.shared.recordPermission == .granted else {
                message = "请允许 iPhone 上的 Dot 使用麦克风。"
                return
            }
        } else {
            guard await AVAudioApplication.requestRecordPermission() else {
                message = "请在 iPhone 的「设置」中允许 Dot 使用麦克风。"
                return
            }
        }
        guard configured, !busy, self.coordinator === coordinator else { return }
        #if PERSONAL_DIAGNOSTICS
        busy = true
        do { try await reclaimWatch() }
        catch {
            busy = false
            message = "手表正在使用语音功能，请先在手表上结束通话。"
            return
        }
        busy = false
        guard configured, self.coordinator === coordinator else { return }
        #endif
        message = nil
        coordinator.start(surface: surface, dot: dot) { [weak self] in
            let media = NativeVoiceMedia(surface: surface)
            media.onFailure = { [weak self] in self?.coordinator?.mediaFailed() }
            media.onLevel = { [weak self] value in self?.level = value }
            media.onEvent = { [weak self] event in
                switch event {
                case .turnCreated: self?.activity = "正在思考"
                case .turnDone: self?.activity = "正在听"
                case .outputTranscript: self?.activity = "正在说话"; self?.outputEvents += 1
                case .inputTranscript: self?.activity = "正在听"; self?.inputEvents += 1
                case .sessionStarted: self?.activity = "正在听"
                case .serviceError: self?.message = "Dot 语音服务出错。"; self?.end()
                default: break
                }
                // No response text, approval payload, or tool request is executed here.
            }
            return media
        }
    }

    func end() { coordinator?.end() }
    #if PERSONAL_DIAGNOSTICS
    private func publishVerifiedHint(_ verified: DotVoiceVerification, credentials: ChatGPTCredentials, http: DotHTTPClient) {
        let dot = verified.dot
        do {
            guard let grant = try PrivateWatchKeychain.record()?.grant, grant.owner == .watch,
                  let current = watchBridge.currentPairing, VoiceControl.pairingMatches(grant.pairing, current) else {
                watchPushStatus = "no_matching_grant"; return
            }
            let hint = try PrivateWatchPush(dot, grant: grant, credentials: credentials)
            try watchBridge.publishHint(hint, for: grant)
            // Start preparing the verified personal room on the phone while the
            // watch may still be asleep. No voice allocation, microphone or SDP.
            let target = DotVoiceVerification.ContextTarget(dot)
            if let last = watchContextAt, (0..<30).contains(Date().timeIntervalSince(last)),
               watchContextTarget == target, ["accepted", "pending"].contains(watchContextStatus) { return }
            watchContextTarget = target
            watchContextTask?.cancel()
            watchContextAt = Date(); watchContextStatus = "pending"
            watchContextTask = Task { [weak self] in
                guard let self, !Task.isCancelled, self.state == .idle,
                      (try? PrivateWatchKeychain.record()?.grant) == grant,
                      let pairing = self.watchBridge.currentPairing,
                      VoiceControl.pairingMatches(grant.pairing, pairing) else {
                    if !Task.isCancelled { self?.watchContextStatus = "skipped"; self?.saveDiagnostics() }
                    return
                }
                let result = await http.prepareContext(for: verified)
                guard !Task.isCancelled else { return }
                self.watchContextStatus = result.outcome
                self.watchContextAt = Date()
                self.saveDiagnostics()
            }
        } catch { watchPushStatus = "push_unavailable" }
    }

    /// Share a recent verified hint or make a bounded read for the current grant.
    /// This request cannot take ownership, load credentials from another source,
    /// start a call, stop CarPlay or replace the Watch sign-in.
    private func replyWithThreadHint(_ request: PrivateWatchMessage, reply: PrivateWatchReply) async {
        watchHintAt = Date()
        defer { saveDiagnostics() }
        do {
            let limit = ContinuousClock.now.advanced(by: .seconds(2))
            while refreshingForWatch && verifiedForWatch == nil && ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(50))
            }
            guard state == .idle, (!busy || refreshingForWatch), let grant = request.grant,
                  try PrivateWatchKeychain.record()?.grant == grant,
                  let pairing = watchBridge.currentPairing, VoiceControl.pairingMatches(grant.pairing, pairing),
                  let credentials = try CredentialStore.read(),
                  pairing.appearance?.accountHash == PairedAppearance.hash(Data(credentials.accountID.utf8))
            else { throw PrivateWatchError.stale }
            let selected: DotIdentity
            if let ready = verifiedForWatch, ready.until > .now, let dot,
               ready.accountHash == pairing.appearance?.accountHash,
               ready.tokenHash == DotHTTPClient.sha256(Data(credentials.accessToken.utf8)) {
                selected = dot
            } else {
                // The phone may have been woken by the Watch without its UI
                // loading. Only perform GETs. Never trigger setup or handover.
                guard !busy, !recoveringHint, ContinuousClock.now < limit else { throw PrivateWatchError.busy }
                recoveringHint = true
                defer { recoveringHint = false }
                let read = DotHTTPClient(credentials: credentials, recordDiagnostics: false)
                selected = try await DotVoiceVerification.boundedRead(limit: ContinuousClock.now.duration(to: limit)) {
                    let current = try await read.discover()
                    guard pairing.appearance?.dotHash == PairedAppearance.hash(Data(current.dotID.utf8))
                    else { throw PrivateWatchError.stale }
                    try await read.verifyThread(current)
                    return current
                }
                guard !busy, state == .idle, watchBridge.currentPairing == pairing,
                      try PrivateWatchKeychain.record()?.grant == grant,
                      let current = try CredentialStore.read(), current.accountID == credentials.accountID,
                      current.accessToken == credentials.accessToken else { throw PrivateWatchError.stale }
            }
            let hint = try PrivateWatchHint.seal(selected, for: request, credentials: credentials)
            watchHintStatus = "foreground_hint_sent"
            reply.send(PrivateWatchMessage(.hintReply, requestID: request.requestID, hint: hint))
        } catch {
            watchHintStatus = "foreground_hint_unavailable"
            reply.send(PrivateWatchMessage(.failed, requestID: request.requestID, error: .stale))
        }
    }

    private func receivePrivateWatchControl(_ request: PrivateWatchMessage, reply: PrivateWatchReply) async {
        if request.kind == .hintRequest {
            await replyWithThreadHint(request, reply: reply)
            return
        }
        guard request.kind == .sync, let publicKey = request.publicKey else {
            reply.send(PrivateWatchMessage(.failed, requestID: request.requestID, error: .invalid)); return
        }
        // If setup was already in progress, an explicit sync can join it. Never
        // interrupt another sync or a handover, or add a phone wait to dial.
        let joinedRefresh = refreshingForWatch
        if joinedRefresh {
            let limit = ContinuousClock.now.advanced(by: .seconds(6))
            while refreshingForWatch && ContinuousClock.now < limit && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
            }
        } else if !configured, !busy, state == .idle { await load() }
        watchSyncJoinedRefresh = joinedRefresh
        watchHintAt = Date()
        guard !Task.isCancelled, configured, !busy, let pairing = watchBridge.currentPairing, pairing.appearance != nil else {
            watchHintStatus = refreshingForWatch ? "refresh_timeout" : (busy ? "busy" : "not_configured")
            saveDiagnostics()
            reply.send(PrivateWatchMessage(.failed, requestID: request.requestID, error: .setup)); return
        }
        busy = true
        defer { busy = false; saveDiagnostics() }
        do {
            // Await the phone/CarPlay coordinator's actual stop acknowledgement.
            if state != .idle {
                coordinator?.end()
                let deadline = ContinuousClock.now.advanced(by: .seconds(25))
                while state != .idle {
                    guard ContinuousClock.now < deadline else { throw PrivateWatchError.release }
                    if case .blocked = state { throw PrivateWatchError.release }
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            guard let credentials = try CredentialStore.read(), watchBridge.currentPairing == pairing,
                  pairing.appearance?.accountHash == PairedAppearance.hash(Data(credentials.accountID.utf8)) else { throw PrivateWatchError.setup }
            let previous = try PrivateWatchKeychain.record()?.grant
            if let previous, previous.owner == .watch {
                guard previous.recipient == publicKey,
                      previous.pairing.installation == pairing.installation,
                      previous.pairing.appearance?.sameDot(as: pairing.appearance!) == true else { throw PrivateWatchError.busy }
            }
            let grant = try PrivateWatchGrant(generation: (previous?.generation ?? 0) + 1, pairing: pairing, owner: .watch, recipient: publicKey)
            let omission: String?
            if let ready = verifiedForWatch {
                if ready.until <= .now { omission = "expired" }
                else if ready.accountHash != pairing.appearance?.accountHash { omission = "account_changed" }
                else if ready.tokenHash != DotHTTPClient.sha256(Data(credentials.accessToken.utf8)) { omission = "credential_changed" }
                else { omission = nil }
            } else { omission = "not_verified" }
            let envelope = try PrivateWatchEnvelope.seal(credentials, for: grant, verifiedDot: omission == nil ? dot : nil)
            // Persist ownership BEFORE delivery, including timeout/lost-reply cases.
            try PrivateWatchKeychain.save(PrivateWatchRecord(grant: grant, credential: nil))
            watchHintAt = Date()
            watchHintStatus = envelope.sealedThread != nil ? "included_in_reply" : (omission ?? "dot_changed")
            watchStatus = envelope.sealedThread != nil ? "语音和会话信息已发给手表" : "语音已转到手表，可以锁定 iPhone"
            reply.send(PrivateWatchMessage(.grant, requestID: request.requestID, grant: grant, envelope: envelope))
        } catch {
            watchHintAt = Date(); watchHintStatus = "sync_failed"
            reply.send(PrivateWatchMessage(.failed, requestID: request.requestID, error: (error as? PrivateWatchError) ?? .setup))
        }
    }

    private func reclaimWatch() async throws {
        guard let previous = try PrivateWatchKeychain.record()?.grant, previous.owner == .watch else { return }
        let revoked = try PrivateWatchGrant(generation: previous.generation + 1, pairing: previous.pairing, owner: .phone, recipient: previous.recipient)
        let reply = try await PrivateWatchChannel.send(PrivateWatchMessage(.revoke, grant: revoked))
        guard reply.kind == .ack, reply.grant == revoked else { throw PrivateWatchError.release }
        try PrivateWatchKeychain.save(PrivateWatchRecord(grant: revoked, credential: nil))
        watchContextTask?.cancel(); watchContextTask = nil
        watchContextTarget = nil; watchContextAt = nil; watchContextStatus = "revoked"
        watchBridge.clearHint()
        watchPushStatus = "revoked"
        watchStatus = "语音已转到 iPhone，重新同步登录后可在手表上通话"
    }

    private func receiveWatchControl(_ request: VoiceControl, reply: VoiceControlReply) async {
        if request.kind == .start {
            do {
                guard try PrivateWatchKeychain.record()?.grant.owner != .watch else {
                    reply.send(request.reply(.failed, error: .busy)); return
                }
            } catch { reply.send(request.reply(.failed, error: .setupNeeded)); return }
            if !configured, !busy, state == .idle { await load() }
            guard configured, !busy, let dot, let coordinator else { reply.send(request.reply(.failed, error: .setupNeeded)); return }
            guard let requestedPairing = request.pairing, let current = watchBridge.currentPairing,
                  VoiceControl.pairingMatches(requestedPairing, current) else { reply.send(request.reply(.failed, error: .pairingMismatch)); return }
            guard watchMedia == nil, state.surface != .watch,
                  state != .blocked(state.surface ?? .watch) else { reply.send(request.reply(.failed, error: .busy)); return }
            let media = RemoteWatchMedia(request: request, reply: reply)
            media.onFailure = { [weak self] in self?.coordinator?.mediaFailed() }
            watchMedia = media
            message = nil
            coordinator.start(surface: .watch, dot: dot) { [weak self] in
                // A transfer emits idle after releasing the previous surface.
                // Restore this reference when the queued Watch start actually runs.
                self?.watchMedia = media
                return media
            }
            return
        }
        guard let media = watchMedia, media.request.sessionID == request.sessionID else {
            reply.send(request.reply(state == .idle && request.kind == .closed ? .closed : .failed,
                                     error: state == .idle && request.kind == .closed ? nil : .unknownSession))
            return
        }
        switch request.kind {
        case .ready: media.acknowledgeReady(); reply.send(request.reply(.ack))
        case .heartbeat:
            guard case .active(.watch, _) = state else { reply.send(request.reply(.failed, error: .busy)); return }
            media.heartbeat(); reply.send(request.reply(.ack))
        case .mute:
            guard case .active(.watch, _) = state, let muted = request.muted else { reply.send(request.reply(.failed, error: .busy)); return }
            coordinator?.setMuted(muted); reply.send(request.reply(.ack, muted: muted))
        case .closed:
            media.acknowledgeClosed()
            if state.surface != .watch {
                coordinator?.cancelPendingStart(for: .watch)
                watchMedia = nil
                reply.send(request.reply(.closed))
                return
            }
            coordinator?.end()
            let deadline = ContinuousClock.now.advanced(by: .seconds(25))
            while state != .idle && ContinuousClock.now < deadline {
                if case .blocked = state { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            reply.send(request.reply(state == .idle ? .closed : .failed, error: state == .idle ? nil : .connectionFailed))
        default: reply.send(request.reply(.failed, error: .invalidMessage))
        }
        saveDiagnostics()
    }
    #endif
    func toggleMute() {
        if case .active(_, let muted) = state { coordinator?.setMuted(!muted) }
    }

    func signOut() {
        guard state == .idle, !busy else { return }
        do {
            try watchBridge.clear()
            try CredentialStore.delete()
            try IdentityStore.delete()
            http = nil; dot = nil; coordinator = nil; cache = nil
            #if PERSONAL_DIAGNOSTICS
            verifiedForWatch = nil; watchVerifiedAt = nil
            watchContextTask?.cancel(); watchContextTask = nil
            watchContextTarget = nil; watchContextAt = nil; watchContextStatus = "reset"
            watchPushAt = nil; watchPushStatus = "reset"
            watchHintAt = nil; watchHintStatus = "reset"; watchSyncJoinedRefresh = false
            #endif
            character = nil; configured = false; identity = nil; message = nil
            privateCredentialsCached = false; setupStep = "signed_out"; setupFailure = nil
            inputEvents = 0; outputEvents = 0
            try CharacterCache.clearAll()
            saveDiagnostics()
        } catch { message = "未能清除登录信息，请重试。" }
    }

    var status: String {
        switch state {
        case .idle: configured ? "已就绪" : "待设置"
        case .starting: "正在连接"
        case .active(_, let muted): muted ? "麦克风已静音" : activity
        case .stopping: "正在挂断"
        case .blocked: "音频已关闭，请再次轻点「挂断」"
        }
    }

    private func syncCharacter(_ cache: CharacterCache) {
        guard let (appearance, data) = cache.pairedCharacter() else { return }
        do { try watchBridge.publish(appearance, image: data) }
        catch { watchStatus = "iPhone 上的 Dot 已就绪，请重新同步手表头像。" }
    }

    private func safeFailure(_ error: Error) -> String {
        if error as? DotError == .timeout { return "identity_timeout" }
        if case .http(let status) = error as? DotError { return "http_\(status)" }
        if let error = error as? URLError { return "network_\(error.code.rawValue)" }
        return "setup_error"
    }

    /// Explicit prototype diagnostics: booleans, state and event counts only.
    /// Never writes transcripts, identifiers, audio, URLs or error payloads.
    private func saveDiagnostics() {
        let report: JSONValue = .object([
            "schema": .number(3), "configured": .bool(configured),
            "build": .string(buildLabel),
            "updated_at": .string(ISO8601DateFormatter().string(from: Date())),
            "carplay_display_connected": .bool(carPlayDisplayConnected),
            "carplay_template_accepted": carPlayTemplateAccepted.map(JSONValue.bool) ?? .null,
            "private_credentials_cached": .bool(privateCredentialsCached),
            "setup_step": .string(setupStep),
            "watch_context_prepare": .string(watchContextStatus),
            "watch_context_prepare_at": watchContextAt.map { .string($0.ISO8601Format(.init(includingFractionalSeconds: true))) } ?? .null,
            "watch_hint_push": .string(watchPushStatus),
            "watch_hint_push_at": watchPushAt.map { .string($0.ISO8601Format(.init(includingFractionalSeconds: true))) } ?? .null,
            "watch_hint_reply": .string(watchHintStatus),
            "watch_hint_reply_at": watchHintAt.map { .string($0.ISO8601Format(.init(includingFractionalSeconds: true))) } ?? .null,
            "watch_verified_at": watchVerifiedAt.map { .string($0.ISO8601Format(.init(includingFractionalSeconds: true))) } ?? .null,
            "watch_sync_joined_refresh": .bool(watchSyncJoinedRefresh),
            "setup_failure": setupFailure.map(JSONValue.string) ?? .null,
            "authentic_character_loaded": .bool(character != nil),
            "state": .string(String(describing: state)),
            "input_transcript_events": .number(Double(inputEvents)),
            "output_transcript_events": .number(Double(outputEvents))
        ])
        try? report.encoded().write(to: diagnosticsURL,
                                  options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
