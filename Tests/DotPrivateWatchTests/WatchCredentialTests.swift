import Foundation
import CryptoKit
import Testing
import DotCore
import DotCompanion
@testable import DotPrivateWatch

struct WatchCredentialTests {
    func pairing() throws -> CharacterPairing {
        try CharacterPairing(installation: UUID(), revision: 1,
            appearance: PairedAppearance(accountHash: PairedAppearance.hash(Data("fixture-account".utf8)),
                dotHash: String(repeating: "b", count: 64), version: String(repeating: "c", count: 64), imageHash: String(repeating: "d", count: 64)))
    }
    func grant(_ key: Curve25519.KeyAgreement.PrivateKey, generation: UInt64 = 1, pairing: CharacterPairing? = nil,
               owner: PrivateWatchGrant.Owner = .watch) throws -> PrivateWatchGrant {
        try PrivateWatchGrant(generation: generation, pairing: pairing ?? self.pairing(), owner: owner, recipient: key.publicKey.rawRepresentation)
    }
    var credentials: ChatGPTCredentials { get throws { try ChatGPTCredentials(accessToken: "fixture-access-token", accountID: "fixture-account") } }

    @Test func encryptionRoundTripAndNoPlaintextOnWire() throws {
        let key = Curve25519.KeyAgreement.PrivateKey(), grant = try grant(key)
        let envelope = try PrivateWatchEnvelope.seal(credentials, for: grant)
        let wire = try PrivateWatchMessage(.grant, grant: grant, envelope: envelope).encoded()
        #expect(!String(decoding: wire, as: UTF8.self).contains("fixture-access-token"))
        #expect(!String(decoding: wire, as: UTF8.self).contains("fixture-account"))
        let message = try PrivateWatchMessage.decode(wire)
        let opened = try #require(message.envelope).open(with: key, grant: grant)
        let expected = try credentials
        #expect(opened.accessToken == expected.accessToken)
        #expect(opened.accountID == expected.accountID)
    }
    @Test func threadHintTravelsOnlyInsideItsMatchingEncryptedEnvelope() throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let dot = try DotIdentity(primary: .object([
            "selection": .object(["available": .bool(true), "aeon_id": .string("fixture-dot"),
                                  "thread_id": .string("fixture-conversation")]),
            "profile": .object(["id": .string("fixture-dot"), "active_root_thread_id": .string("fixture-conversation")])
        ]))
        let appearance = try PairedAppearance(accountHash: PairedAppearance.hash(Data("fixture-account".utf8)),
            dotHash: PairedAppearance.hash(Data(dot.dotID.utf8)), version: String(repeating: "c", count: 64),
            imageHash: String(repeating: "d", count: 64))
        let pair = try CharacterPairing(installation: UUID(), revision: 1, appearance: appearance)
        let current = try grant(key, pairing: pair)
        let issued = Date(timeIntervalSince1970: 1200)
        let push = try PrivateWatchPush(dot, grant: current, credentials: credentials, now: issued)
        let wirePush = try JSONEncoder().encode(push)
        let wireText = String(decoding: wirePush, as: UTF8.self)
        #expect(!wireText.contains(dot.threadID) && !wireText.contains(dot.dotID) && !wireText.contains("fixture-account"))
        let delivered = try JSONDecoder().decode(PrivateWatchPush.self, from: wirePush)
        let openedPush = try delivered.open(grant: current, key: key, credentials: credentials, now: issued.addingTimeInterval(180))
        #expect(openedPush.target == DotVoiceVerification.Target(dot) && openedPush.age == .seconds(180))
        for skew in [-6.0, 300.0] {
            #expect(throws: PrivateWatchError.stale) {
                _ = try delivered.open(grant: current, key: key, credentials: credentials, now: issued.addingTimeInterval(skew))
            }
        }
        let newer = try grant(key, generation: 2, pairing: pair)
        #expect(throws: (any Error).self) { _ = try delivered.open(grant: newer, key: key, credentials: credentials, now: issued) }
        let moved = try JSONDecoder().decode(PrivateWatchPush.self, from: Data(wireText.replacingOccurrences(of: "1200000", with: "1200001").utf8))
        #expect(throws: (any Error).self) { _ = try moved.open(grant: current, key: key, credentials: credentials, now: issued) }
        let request = PrivateWatchMessage(.hintRequest, grant: current)
        let receivedRequest = try PrivateWatchMessage.decode(request.encoded())
        let hint = try PrivateWatchHint.seal(dot, for: receivedRequest, credentials: credentials)
        let hintWire = try PrivateWatchMessage(.hintReply, requestID: request.requestID, hint: hint).encoded()
        let hintReply = try PrivateWatchMessage.decode(hintWire)
        #expect(hintReply.grant == nil && hintReply.envelope == nil && hintReply.requestID == request.requestID)
        #expect(!String(decoding: hintWire, as: UTF8.self).contains(dot.threadID))
        let encrypted = try #require(hintReply.hint)
        let original = try credentials
        #expect(try encrypted.open(for: request, key: key, credentials: original) == DotVoiceVerification.Target(dot))
        let stale = PrivateWatchMessage(.hintRequest, grant: current)
        let renewed = try ChatGPTCredentials(accessToken: original.accessToken + "-rotated", accountID: original.accountID)
        #expect(throws: (any Error).self) { try encrypted.open(for: stale, key: key, credentials: original) }
        #expect(throws: (any Error).self) { try encrypted.open(for: request, key: key, credentials: renewed) }
        #expect(throws: PrivateWatchError.invalid) { try PrivateWatchMessage(.hintReply, grant: current, hint: hint).encoded() }
        #expect(throws: PrivateWatchError.invalid) { try PrivateWatchMessage(.sync, publicKey: current.recipient, hint: hint).encoded() }
        let envelope = try PrivateWatchEnvelope.seal(credentials, for: current, verifiedDot: dot)
        let wire = try PrivateWatchMessage(.grant, grant: current, envelope: envelope).encoded()
        #expect(!String(decoding: wire, as: UTF8.self).contains(dot.threadID))
        let received = try #require(PrivateWatchMessage.decode(wire).envelope)
        let opened = try received.openForSync(with: key, grant: current)
        #expect(opened.hint == DotVoiceVerification.Target(dot))
        let stored = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(opened.credential)) as? [String: Any])
        #expect(Set(stored.keys) == ["accessToken", "accountID"])
        let old = try PrivateWatchEnvelope.seal(credentials, for: current)
        #expect(try old.openForSync(with: key, grant: current).hint == nil)
        let wrongDot = try PrivateWatchEnvelope.seal(credentials, for: grant(key), verifiedDot: dot)
        #expect(wrongDot.sealedThread == nil)
        var altered = try #require(received.sealedThread)
        altered[0] ^= 1
        let invalid = PrivateWatchEnvelope(ephemeralPublicKey: received.ephemeralPublicKey,
                                           ciphertext: received.ciphertext, sealedThread: altered)
        #expect(throws: (any Error).self) { try invalid.openForSync(with: key, grant: current) }
    }

    @Test func otherWatchAndTamperedGrantCannotDecrypt() throws {
        let key = Curve25519.KeyAgreement.PrivateKey(), pairing = try pairing(), grant = try grant(key, pairing: pairing)
        let envelope = try PrivateWatchEnvelope.seal(credentials, for: grant)
        #expect(throws: (any Error).self) { try envelope.open(with: .init(), grant: grant) }
        let changed = try self.grant(key, generation: 2, pairing: pairing)
        #expect(throws: (any Error).self) { try envelope.open(with: key, grant: changed) }
        var bytes = envelope.ciphertext; bytes[bytes.count - 1] ^= 1
        #expect(throws: (any Error).self) { try PrivateWatchEnvelope(ephemeralPublicKey: envelope.ephemeralPublicKey, ciphertext: bytes).open(with: key, grant: grant) }
    }
    @Test func replayCannotRestoreRevokedCredential() throws {
        let key = Curve25519.KeyAgreement.PrivateKey(), pairing = try pairing()
        let old = try grant(key, pairing: pairing)
        let revoke = try grant(key, generation: 2, pairing: pairing, owner: .phone)
        #expect(throws: PrivateWatchError.stale) { try old.follows(revoke) }
        try revoke.follows(revoke)
        try grant(key, generation: 3, pairing: pairing).follows(revoke)
    }
    @Test func accountAndInstallationCannotChangeUnderAnOutstandingGrant() throws {
        let key = Curve25519.KeyAgreement.PrivateKey(), old = try grant(key)
        #expect(throws: PrivateWatchError.stale) { try grant(key, generation: 2).follows(old) }
        #expect(throws: PrivateWatchError.invalid) {
            try PrivateWatchEnvelope.seal(ChatGPTCredentials(accessToken: "fixture", accountID: "other-account"), for: old)
        }
    }
    @Test func noCredentialToPhoneAndBoundedStrictMessages() throws {
        let key = Curve25519.KeyAgreement.PrivateKey(), grant = try grant(key, owner: .phone)
        #expect(throws: PrivateWatchError.invalid) { try PrivateWatchEnvelope.seal(credentials, for: grant) }
        #expect(throws: PrivateWatchError.invalid) { try PrivateWatchMessage.decode(Data(repeating: 0, count: 65 * 1024)) }
        let data = try PrivateWatchMessage(.sync, publicKey: key.publicKey.rawRepresentation).encoded()
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["refreshToken"] = "fixture"
        #expect(throws: PrivateWatchError.invalid) { try PrivateWatchMessage.decode(JSONSerialization.data(withJSONObject: object)) }
    }
}
