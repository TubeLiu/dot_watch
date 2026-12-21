#if PERSONAL_DIAGNOSTICS
import Foundation
import CryptoKit
import DotCore
import DotCompanion

enum PrivateWatchError: String, Error { case invalid, stale, setup, busy, storage, unreachable, timeout, release }

/// Durable permission to start voice, independent of phone liveness. Ownership
/// returns to the phone only after the Watch acknowledges release and revocation.
struct PrivateWatchGrant: Codable, Sendable, Equatable {
    enum Owner: String, Codable, Sendable { case phone, watch }
    let schema: Int
    let generation: UInt64
    let pairing: CharacterPairing
    let owner: Owner
    let recipient: Data

    init(generation: UInt64, pairing: CharacterPairing, owner: Owner, recipient: Data) throws {
        schema = 1; self.generation = generation; self.pairing = pairing
        self.owner = owner; self.recipient = recipient
        try validate()
    }
    func validate() throws {
        try pairing.validate()
        guard schema == 1, generation > 0, generation < UInt64.max,
              recipient.count == 32, pairing.appearance != nil else { throw PrivateWatchError.invalid }
    }
    func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
    func follows(_ previous: Self?) throws {
        try validate()
        guard let previous else { return }
        // A new installation must first acknowledge the old grant's revocation.
        if pairing.installation != previous.pairing.installation {
            guard previous.owner == .phone else { throw PrivateWatchError.stale }
            return
        }
        guard generation > previous.generation || self == previous else { throw PrivateWatchError.stale }
    }
}

/// Only access token/account ID are encoded, never passwords or refresh tokens.
struct PrivateWatchCredential: Codable, Sendable {
    let accessToken: String
    let accountID: String
    init(_ credentials: ChatGPTCredentials) throws {
        accessToken = credentials.accessToken; accountID = credentials.accountID
        _ = try checked()
    }
    func checked() throws -> ChatGPTCredentials {
        guard accessToken.utf8.count <= 32 * 1024, accountID.utf8.count <= 256 else { throw PrivateWatchError.invalid }
        return try ChatGPTCredentials(accessToken: accessToken, accountID: accountID)
    }
    func matches(_ grant: PrivateWatchGrant) throws {
        _ = try checked()
        guard grant.owner == .watch,
              grant.pairing.appearance?.accountHash == PairedAppearance.hash(Data(accountID.utf8)) else { throw PrivateWatchError.invalid }
    }
}

struct PrivateWatchEnvelope: Codable, Sendable {
    let ephemeralPublicKey: Data
    let ciphertext: Data
    // Optional sidecar. Older readers ignore it. The allowlisted credential
    // payload and its Keychain representation stay unchanged.
    let sealedThread: Data?
    init(ephemeralPublicKey: Data, ciphertext: Data, sealedThread: Data? = nil) {
        self.ephemeralPublicKey = ephemeralPublicKey; self.ciphertext = ciphertext; self.sealedThread = sealedThread
    }
    private static let threadContext = Data("DotWatch read-only thread v1".utf8)
    private static let info = Data("DotWatch private credential sync v1".utf8)

    static func seal(_ credentials: ChatGPTCredentials, for grant: PrivateWatchGrant,
                     verifiedDot: DotIdentity? = nil) throws -> Self {
        let value = try PrivateWatchCredential(credentials); try value.matches(grant)
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: grant.recipient)
        let aad = try grant.encoded()
        let key = try ephemeral.sharedSecretFromKeyAgreement(with: peer)
            .hkdfDerivedSymmetricKey(using: SHA256.self, salt: aad, sharedInfo: info, outputByteCount: 32)
        let sealed = try AES.GCM.seal(JSONEncoder().encode(value), using: key, authenticating: aad)
        guard let combined = sealed.combined else { throw PrivateWatchError.invalid }
        var sealedThread: Data?
        if let dot = verifiedDot,
           grant.pairing.appearance?.dotHash == PairedAppearance.hash(Data(dot.dotID.utf8)) {
            // CryptoKit generates a fresh nonce. Bind the hint to this exact
            // credential envelope with separate authenticated data.
            sealedThread = try AES.GCM.seal(Data(dot.threadID.utf8), using: key,
                                            authenticating: threadContext + aad + combined).combined
        }
        return Self(ephemeralPublicKey: ephemeral.publicKey.rawRepresentation, ciphertext: combined,
                    sealedThread: sealedThread)
    }

    func open(with key: Curve25519.KeyAgreement.PrivateKey, grant: PrivateWatchGrant) throws -> PrivateWatchCredential {
        try openForSync(with: key, grant: grant).credential
    }

    func openForSync(with key: Curve25519.KeyAgreement.PrivateKey, grant: PrivateWatchGrant) throws
        -> (credential: PrivateWatchCredential, hint: DotVoiceVerification.Target?) {
        guard key.publicKey.rawRepresentation == grant.recipient, ephemeralPublicKey.count == 32,
              ciphertext.count <= 48 * 1024 else { throw PrivateWatchError.invalid }
        let aad = try grant.encoded()
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephemeralPublicKey)
        let symmetric = try key.sharedSecretFromKeyAgreement(with: peer)
            .hkdfDerivedSymmetricKey(using: SHA256.self, salt: aad, sharedInfo: Self.info, outputByteCount: 32)
        let data = try AES.GCM.open(AES.GCM.SealedBox(combined: ciphertext), using: symmetric, authenticating: aad)
        guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(fields.keys) == ["accessToken", "accountID"] else { throw PrivateWatchError.invalid }
        let value = try JSONDecoder().decode(PrivateWatchCredential.self, from: data)
        try value.matches(grant)
        guard let sealedThread else { return (value, nil) }
        guard sealedThread.count <= 156, let hash = grant.pairing.appearance?.dotHash else {
            throw PrivateWatchError.invalid
        }
        let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: sealedThread), using: symmetric,
                                     authenticating: Self.threadContext + aad + ciphertext)
        guard let thread = String(data: bytes, encoding: .utf8) else { throw PrivateWatchError.invalid }
        return (value, try DotVoiceVerification.Target(dotHash: hash, threadID: thread))
    }
}

/// A read-only route hint for an existing grant. No credential is sent, stored
/// or replaced. Both devices must still have the matching credential locally.
struct PrivateWatchHint: Codable, Sendable {
    let ephemeralPublicKey: Data
    let ciphertext: Data
    private static let context = Data("DotWatch foreground thread hint v1".utf8)

    private static func binding(_ request: PrivateWatchMessage, _ credentials: ChatGPTCredentials,
                                pushedAtMS: Int64?) throws -> Data {
        guard request.kind == .hintRequest, let grant = request.grant else { throw PrivateWatchError.invalid }
        try PrivateWatchCredential(credentials).matches(grant)
        var aad = try grant.encoded() + Data(request.requestID.uuidString.utf8) + Data(SHA256.hash(data: Data(credentials.accessToken.utf8)))
        if let pushedAtMS { aad.append(Data(("push-v1/" + String(pushedAtMS)).utf8)) }
        return aad
    }

    static func seal(_ dot: DotIdentity, for request: PrivateWatchMessage, credentials: ChatGPTCredentials,
                     pushedAtMS: Int64? = nil) throws -> Self {
        let aad = try binding(request, credentials, pushedAtMS: pushedAtMS)
        guard let grant = request.grant, grant.pairing.appearance?.dotHash == PairedAppearance.hash(Data(dot.dotID.utf8))
        else { throw PrivateWatchError.invalid }
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: grant.recipient)
        let key = try ephemeral.sharedSecretFromKeyAgreement(with: peer)
            .hkdfDerivedSymmetricKey(using: SHA256.self, salt: aad, sharedInfo: context, outputByteCount: 32)
        let box = try AES.GCM.seal(Data(dot.threadID.utf8), using: key, authenticating: aad)
        guard let data = box.combined else { throw PrivateWatchError.invalid }
        return Self(ephemeralPublicKey: ephemeral.publicKey.rawRepresentation, ciphertext: data)
    }

    func open(for request: PrivateWatchMessage, key: Curve25519.KeyAgreement.PrivateKey,
              credentials: ChatGPTCredentials, pushedAtMS: Int64? = nil) throws -> DotVoiceVerification.Target {
        let aad = try Self.binding(request, credentials, pushedAtMS: pushedAtMS)
        guard let grant = request.grant, let hash = grant.pairing.appearance?.dotHash,
              grant.recipient == key.publicKey.rawRepresentation, ephemeralPublicKey.count == 32,
              (29...156).contains(ciphertext.count) else { throw PrivateWatchError.invalid }
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephemeralPublicKey)
        let symmetric = try key.sharedSecretFromKeyAgreement(with: peer)
            .hkdfDerivedSymmetricKey(using: SHA256.self, salt: aad, sharedInfo: Self.context, outputByteCount: 32)
        let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: ciphertext), using: symmetric, authenticating: aad)
        guard let thread = String(data: bytes, encoding: .utf8) else { throw PrivateWatchError.invalid }
        return try DotVoiceVerification.Target(dotHash: hash, threadID: thread)
    }
}

/// Latest-state delivery contains only ciphertext, a random correlation ID and
/// authenticated issuance time. The receiver reconstructs the grant locally.
struct PrivateWatchPush: Codable, Sendable {
    static let contextKey = "dot-sealed-hint-v1"
    static let prefix = Data("dot-sealed-hint-v1:".utf8)
    let requestID: UUID
    let issuedMS: Int64
    let hint: PrivateWatchHint

    init(_ dot: DotIdentity, grant: PrivateWatchGrant, credentials: ChatGPTCredentials, now: Date = Date()) throws {
        let request = PrivateWatchMessage(.hintRequest, grant: grant)
        requestID = request.requestID
        issuedMS = Int64(now.timeIntervalSince1970 * 1000)
        hint = try PrivateWatchHint.seal(dot, for: request, credentials: credentials, pushedAtMS: issuedMS)
    }

    func open(grant: PrivateWatchGrant, key: Curve25519.KeyAgreement.PrivateKey,
              credentials: ChatGPTCredentials, now: Date = Date()) throws -> (target: DotVoiceVerification.Target, age: Duration) {
        let elapsed = now.timeIntervalSince1970 * 1000 - Double(issuedMS)
        guard (-5000..<300000).contains(elapsed) else { throw PrivateWatchError.stale }
        let request = PrivateWatchMessage(.hintRequest, requestID: requestID, grant: grant)
        let target = try hint.open(for: request, key: key, credentials: credentials, pushedAtMS: issuedMS)
        return (target, .milliseconds(Int64(max(0, elapsed))))
    }
}

struct PrivateWatchMessage: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case sync, grant, revoke, ack, failed, hintRequest, hintReply }
    let schema: Int
    let kind: Kind
    let requestID: UUID
    let publicKey: Data?
    let grant: PrivateWatchGrant?
    let envelope: PrivateWatchEnvelope?
    let hint: PrivateWatchHint?
    let error: PrivateWatchError?

    init(_ kind: Kind, requestID: UUID = UUID(), publicKey: Data? = nil, grant: PrivateWatchGrant? = nil,
         envelope: PrivateWatchEnvelope? = nil, hint: PrivateWatchHint? = nil, error: PrivateWatchError? = nil) {
        schema = 1; self.kind = kind; self.requestID = requestID; self.publicKey = publicKey
        self.grant = grant; self.envelope = envelope; self.hint = hint; self.error = error
    }
    func encoded() throws -> Data {
        try validate(); let data = try JSONEncoder().encode(self)
        guard data.count <= 64 * 1024 else { throw PrivateWatchError.invalid }; return data
    }
    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 64 * 1024, !data.isEmpty,
              let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(fields.keys).isSubset(of: ["schema", "kind", "requestID", "publicKey", "grant", "envelope", "hint", "error"]) else { throw PrivateWatchError.invalid }
        let value = try JSONDecoder().decode(Self.self, from: data); try value.validate(); return value
    }
    private func validate() throws {
        guard schema == 1 else { throw PrivateWatchError.invalid }
        try grant?.validate()
        guard (kind == .hintReply) == (hint != nil) else { throw PrivateWatchError.invalid }
        switch kind {
        case .hintRequest: guard grant?.owner == .watch, publicKey == nil, envelope == nil, error == nil else { throw PrivateWatchError.invalid }
        case .hintReply: guard grant == nil, publicKey == nil, envelope == nil, error == nil else { throw PrivateWatchError.invalid }
        case .sync: guard publicKey?.count == 32, grant == nil, envelope == nil, error == nil else { throw PrivateWatchError.invalid }
        case .grant: guard publicKey == nil, grant?.owner == .watch, envelope != nil, error == nil else { throw PrivateWatchError.invalid }
        case .revoke: guard publicKey == nil, grant?.owner == .phone, envelope == nil, error == nil else { throw PrivateWatchError.invalid }
        case .ack: guard publicKey == nil, grant?.owner == .phone, envelope == nil, error == nil else { throw PrivateWatchError.invalid }
        case .failed: guard publicKey == nil, grant == nil, envelope == nil, error != nil else { throw PrivateWatchError.invalid }
        }
    }
}
extension PrivateWatchError: Codable {}
#endif
