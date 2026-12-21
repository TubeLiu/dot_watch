import Foundation
@preconcurrency import WatchConnectivity
import DotCompanion

/// Character/revocation and private setup. Tokens cross only inside a Watch-key
/// encrypted, correlated setup reply, never character context or transfer files.
@MainActor final class PhoneCharacterBridge: NSObject, WCSessionDelegate {
    var onStatus: ((String) -> Void)?
    #if PERSONAL_DIAGNOSTICS
    var onVoiceControl: ((VoiceControl, VoiceControlReply) -> Void)?
    var onPrivateWatchControl: ((PrivateWatchMessage, PrivateWatchReply) -> Void)?
    var currentPairing: CharacterPairing? { store?.current }
    private var pendingHint: (grant: PrivateWatchGrant, data: Data, expires: ContinuousClock.Instant)?
    var onHintPublication: ((String) -> Void)?

    func publishHint(_ hint: PrivateWatchPush, for grant: PrivateWatchGrant) throws {
        let data = try JSONEncoder().encode(hint)
        guard data.count <= 2048, grant.owner == .watch, let pairing = currentPairing,
              VoiceControl.pairingMatches(grant.pairing, pairing) else { throw PrivateWatchError.stale }
        pendingHint = (grant, data, .now.advanced(by: .seconds(300)))
        onHintPublication?("pending")
        flushHint()
    }

    func clearHint() {
        pendingHint = nil
        flushHint()
    }

    private func flushHint() {
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled,
              let state = currentPairing else { return }
        do { try sendContext(state, encoded: state.encoded()) }
        catch { onHintPublication?("context_failed") }
    }
    #endif
    private var store: PairingPublicationStore?
    private let outbox = URL.applicationSupportDirectory.appendingPathComponent("WatchOutbox", isDirectory: true)
    private let session = WCSession.default

    override init() {
        super.init()
        guard !ReadmeDemo.enabled else { return }
        store = try? PairingPublicationStore(directory: URL.applicationSupportDirectory.appendingPathComponent("WatchPairing", isDirectory: true))
        #if !PERSONAL_DIAGNOSTICS
        // Public upgrades revoke private artwork before WCSession can publish it.
        do { try store?.publish(appearance: nil, image: nil) }
        catch { store = nil }
        #endif
        guard WCSession.isSupported() else { return }
        session.delegate = self
        session.activate()
    }

    func publish(_ appearance: PairedAppearance, image: Data) throws {
        guard let store else { throw PairingError.invalidState }
        try store.publish(appearance: appearance, image: image)
        flush()
    }

    func clear() throws {
        guard let store else { throw PairingError.invalidState }
        try store.publish(appearance: nil, image: nil)
        for transfer in session.outstandingFileTransfers where transfer.file.metadata?["dot-character"] as? Int == 1 {
            transfer.cancel()
        }
        if FileManager.default.fileExists(atPath: outbox.path) { try FileManager.default.removeItem(at: outbox) }
        flush()
    }

    private func sendContext(_ state: CharacterPairing, encoded: Data) throws {
        var context = ["dot-character-state": encoded]
        #if PERSONAL_DIAGNOSTICS
        if let hint = pendingHint, hint.expires > .now,
           VoiceControl.pairingMatches(hint.grant.pairing, state),
           (try? PrivateWatchKeychain.record()?.grant) == hint.grant {
            context[PrivateWatchPush.contextKey] = hint.data
        } else { pendingHint = nil }
        #endif
        try session.updateApplicationContext(context)
        #if PERSONAL_DIAGNOSTICS
        if let data = context[PrivateWatchPush.contextKey] {
            if session.isReachable {
                session.sendMessageData(PrivateWatchPush.prefix + data, replyHandler: nil, errorHandler: nil)
            }
            onHintPublication?(session.isReachable ? "context_and_message" : "context_queued")
        }
        #endif
    }

    private func flush() {
        guard session.activationState == .activated else { return }
        guard session.isPaired else { onStatus?("请先将 Apple Watch 与 iPhone 配对，再同步 Dot。"); return }
        guard session.isWatchAppInstalled else { onStatus?("请在 Apple Watch 上安装 Dot。"); return }
        guard let store, let state = store.current else {
            onStatus?("请在 iPhone 上打开 Dot，完成手表设置。"); return
        }
        do {
            let encoded = try state.encoded()
            for transfer in session.outstandingFileTransfers where transfer.file.metadata?["dot-character"] as? Int == 1 && transfer.file.metadata?["dot-character-state"] as? Data != encoded {
                transfer.cancel()
            }
            try sendContext(state, encoded: encoded)
            if session.isReachable { session.sendMessageData(encoded, replyHandler: nil, errorHandler: nil) }
            guard let appearance = state.appearance else {
                onStatus?("手表将在下次连接时退出登录。"); return
            }
            if session.outstandingFileTransfers.contains(where: { $0.file.metadata?["dot-character-state"] as? Data == encoded }) {
                onStatus?("正在把 Dot 同步到手表…"); return
            }
            let image = try Data(contentsOf: store.imageURL)
            try CompanionStorage.validateImage(image, appearance: appearance)
            try CompanionStorage.prepare(outbox)
            // Each transfer owns an immutable file until WCSession finishes it.
            let file = outbox.appendingPathComponent("\(state.installation.uuidString)-\(state.revision).png")
            if !FileManager.default.fileExists(atPath: file.path) {
                try CompanionStorage.write(image, to: file)
            }
            session.transferFile(file, metadata: ["dot-character": 1, "dot-character-state": encoded])
            onStatus?("正在把 Dot 同步到手表…")
        } catch { onStatus?("请在两台设备上打开 Dot，重新同步头像。") }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor [weak self] in self?.flush() }
    }
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }
    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor [weak self] in self?.flush() }
    }
    nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
        guard messageData == Data("refresh-character-v1".utf8) else { return }
        Task { @MainActor [weak self] in self?.flush() }
    }
    nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data, replyHandler: @escaping (Data) -> Void) {
        #if PERSONAL_DIAGNOSTICS
        if let message = try? PrivateWatchMessage.decode(messageData) {
            let reply = PrivateWatchReply(replyHandler)
            Task { @MainActor [weak self] in
                guard let handler = self?.onPrivateWatchControl else {
                    reply.send(PrivateWatchMessage(.failed, requestID: message.requestID, error: .setup)); return
                }
                handler(message, reply)
            }
            return
        }
        guard let message = try? VoiceControl.decode(messageData) else { replyHandler(Data()); return }
        let reply = VoiceControlReply(replyHandler)
        Task { @MainActor [weak self] in
            guard let self, let handler = self.onVoiceControl else { reply.send(message.reply(.failed, error: .setupNeeded)); return }
            handler(message, reply)
        }
        #else
        replyHandler(Data())
        #endif
    }
    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        guard fileTransfer.file.metadata?["dot-character"] as? Int == 1 else { return }
        let url = fileTransfer.file.fileURL
        let succeeded = error == nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Never remove a file still referenced by another transfer.
            if url.deletingLastPathComponent() == outbox,
               !self.session.outstandingFileTransfers.contains(where: { $0.file.fileURL == url }) {
                try? FileManager.default.removeItem(at: url)
            }
            onStatus?(succeeded ? "Dot 头像已发送到手表。" : "请在两台设备上打开 Dot，重新同步头像。")
        }
    }
}
