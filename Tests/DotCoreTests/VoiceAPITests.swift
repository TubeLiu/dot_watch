import Foundation
import Testing
@testable import DotCore

final class MockProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var responses: [(Int, [String: String], Data)] = []
    nonisolated(unsafe) private static var requests: [URLRequest] = []
    nonisolated(unsafe) private static var stalledStops = 0
    static func prepare(_ values: [(Int, [String: String], Data)], stallNextStop: Bool = false, stallCount: Int = 0) {
        lock.withLock { responses = values; requests = []; stalledStops = stallNextStop ? 1 : stallCount }
    }
    static var recorded: [URLRequest] { lock.withLock { requests } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = Self.lock.withLock { () -> (Int, [String: String], Data)? in
            Self.requests.append(request)
            if Self.stalledStops > 0, request.url?.path.hasSuffix("/stop") == true {
                Self.stalledStops -= 1
                // No completion: exercise URLSession cancellation at the stop
                // deadline, rather than a synthetic server response.
                return nil
            }
            return Self.responses.isEmpty ? (599, [:], Data()) : Self.responses.removeFirst()
        }
        guard let response else { return }
        if response.0 == 0 { return } // Stalled GET, cancelled by the read budget.
        if response.0 < 0 {
            client?.urlProtocol(self, didFailWithError: URLError(URLError.Code(rawValue: response.0)))
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: response.0, httpVersion: nil, headerFields: response.1)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response.2)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized)
struct VoiceAPITests {
    private func httpClient() throws -> DotHTTPClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockProtocol.self]
        let http = DotHTTPClient(credentials: try ChatGPTCredentials(accessToken: "fixture-token", accountID: "fixture-account"), session: URLSession(configuration: config))
        return http
    }
    func client(stopDeadline: Duration? = nil, policy: DotStopPolicy? = nil) throws -> DotVoiceAPI {
        let http = try httpClient()
        if let policy { return DotVoiceAPI(http: http, stopPolicy: policy) }
        return DotVoiceAPI(http: http, stopDeadline: stopDeadline)
    }
    func dot() throws -> DotIdentity { try DotIdentity(primary: IdentityTests().fixture()) }
    var created: (Int, [String: String], Data) { (201, ["Location": "https://untrusted.test/rtc_fixture"], Data("v=0\r\n".utf8)) }

    private func payload(_ request: URLRequest) throws -> JSONValue {
        if let data = request.httpBody { return try JSONValue.decode(data) }
        let stream = try #require(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var data = Data(), bytes = [UInt8](repeating: 0, count: 1024)
        while data.count < 4096 {
            let length = stream.read(&bytes, maxLength: bytes.count)
            guard length > 0 else { break }
            data.append(contentsOf: bytes.prefix(length))
        }
        return try JSONValue.decode(data)
    }

    private func live(_ status: Int = 201, id: String = "prepared", call: String = "live_fixture",
                      expires: Int = Int(Date.now.timeIntervalSince1970) + 60,
                      answer: String = "v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n") throws -> (Int, [String: String], Data) {
        let data = try JSONValue.object([
            "id": .string(id), "call_id": .string(call), "expires_at": .number(Double(expires)),
            "transport": .object(["type": .string("webrtc"), "sdp": .string(answer)])
        ]).encoded()
        return (status, ["Location": "https://other.invalid/rtc_ignore"], data)
    }

    private func verified(_ extra: [String: JSONValue]) async throws -> DotVoiceVerification {
        var input = try IdentityTests().fixture().object!
        var profile = input["profile"]!.object!
        profile.merge(extra) { _, value in value }
        input["profile"] = .object(profile)
        let selected = try DotIdentity(primary: .object(input))
        return try await DotVoiceVerification.run(hint: nil) { selected } verify: { _ in }
    }

    @Test func stopPoolIsBoundedAndNeverUsesAnAuthenticatedCallURL() async throws {
        let http = try httpClient()
        #expect(DotHTTPClient.stopPoolDelays == [.milliseconds(2200)] + Array(repeating: .milliseconds(650), count: 4))
        let delays = Array(repeating: Duration.milliseconds(5), count: 8)
        MockProtocol.prepare(Array(repeating: (204, [:], Data()), count: 5))
        #expect(await http.maintainStopPool(delays: delays) == "completed")
        #expect(MockProtocol.recorded.count == 5)
        for request in MockProtocol.recorded {
            #expect(request.httpMethod == "HEAD" && request.url?.absoluteString == "https://chatgpt.com/")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(request.value(forHTTPHeaderField: "ChatGPT-Account-Id") == nil)
            #expect(!request.httpShouldHandleCookies && request.httpBody == nil)
        }
        MockProtocol.prepare([(429, [:], Data())])
        #expect(await http.maintainStopPool(delays: delays) == "rejected")
        #expect(MockProtocol.recorded.count == 1)
    }

    @Test func endDuringPendingHeadCancelsWithoutRetry() async throws {
        let http = try httpClient()
        MockProtocol.prepare([(0, [:], Data())])
        let maintenance = Task { await http.maintainStopPool(delays: [.zero, .zero]) }
        for _ in 0..<100 where MockProtocol.recorded.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(MockProtocol.recorded.first?.httpMethod == "HEAD")
        maintenance.cancel()
        #expect(await maintenance.value == "cancelled")
        #expect(MockProtocol.recorded.count == 1)
    }

    @Test func hangupCancelsMaintenanceWithoutBlockingOrDuplicatingStop() async throws {
        let http = try httpClient()
        let api = DotVoiceAPI(http: http, stopPolicy: .watchDefault)
        MockProtocol.prepare([try live(), (200, [:], Data())])
        let call = try await api.create(dot: dot(), offerSDP: "v=0", route: .edge)
        let warming = Task { await http.maintainStopPool() }
        await Task.yield()
        warming.cancel()
        try await api.stop(call, retryOnTimeout: true, durationMS: 100)
        #expect(await warming.value == "cancelled")
        #expect(MockProtocol.recorded.count == 2)
        #expect(MockProtocol.recorded.last?.url?.path.hasSuffix("/stop") == true)
        #expect(await api.stopOutcome == .acknowledged)
    }

    @Test func stopWarmupUsesSameOriginWithoutAuthorizationOrSideEffects() async throws {
        MockProtocol.prepare([(204, [:], Data()), (503, [:], Data())])
        let client = try httpClient()
        for _ in 0..<2 {
            let status = await client.warmStopConnection()
            #expect(status == "responded")
        }
        let requests = MockProtocol.recorded
        #expect(requests.count == 2)
        for request in requests {
            #expect(request.httpMethod == "HEAD" && request.url?.absoluteString == "https://chatgpt.com/")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(request.value(forHTTPHeaderField: "ChatGPT-Account-Id") == nil)
            #expect(request.httpBody == nil && request.httpBodyStream == nil)
        }
    }

    @Test func preparesOnlyTheVerifiedPersonalRoomWithoutContent() async throws {
        MockProtocol.prepare([(202, [:], Data())])
        let selection = try await verified(["messaging_room_id": .string("room-fixture")])
        let result = try await httpClient().prepareContext(for: selection)
        #expect(result.status == 202 && result.outcome == "accepted" && result.source == "profile")
        let sent = MockProtocol.recorded
        try #require(sent.count == 1)
        #expect(sent[0].url?.absoluteString == "https://chatgpt.com/backend-api/messaging/rooms/room-fixture/aeon/prepare")
        #expect(sent[0].httpMethod == "POST" && sent[0].httpBody == nil && sent[0].httpBodyStream == nil)
        #expect(DotHTTPDiagnostics.label(sent[0].url!) == "context_prepare")
    }

    @Test func lookupValidatesBothIDsBeforeNonRetryableWarmup() async throws {
        for mismatch in ["id", "active_root_thread_id", "neither"] {
            var profile = try IdentityTests().fixture()["profile"].object!
            profile["messaging_room_id"] = .string("room-fixture")
            if mismatch != "neither" { profile[mismatch] = .string("foreign") }
            MockProtocol.prepare([(200, [:], try JSONValue.object(profile).encoded()), (503, [:], Data())])
            let result = try await httpClient().prepareContext(for: verified([:]))
            let sent = MockProtocol.recorded
            #expect(sent.first?.url?.path == "/backend-api/tbo/by-thread/fixture-thread")
            #expect(sent.first?.httpMethod == "GET")
            #expect(sent.count == (mismatch == "neither" ? 2 : 1))
            #expect(result.outcome == (mismatch == "neither" ? "rejected" : "mismatch"))
        }
    }

    @Test func skipsInvalidSharedAndManagedRoomsWithoutNetwork() async throws {
        for extra: [String: JSONValue] in [["messaging_room_id": .string("unsafe/room")], ["scope": .string("shared")],
                                         ["is_managed_dot": .bool(true)], ["created_by_me": .bool(false)],
                                         ["service_account_account_user_id": .string("ignored")]] {
            MockProtocol.prepare([])
            let result = try await httpClient().prepareContext(for: verified(extra))
            #expect(result.outcome == "ineligible" && MockProtocol.recorded.isEmpty)
        }
    }

    @Test func stalledDiscoveryCancelsBeforeNormalNetworkTimeout() async throws {
        MockProtocol.prepare([(0, [:], Data())])
        let http = try httpClient()
        let start = ContinuousClock.now
        await #expect(throws: DotError.timeout) {
            try await DotVoiceVerification.boundedRead(limit: .milliseconds(120)) { try await http.discover() }
        }
        #expect(start.duration(to: .now) < .seconds(2))
        #expect(MockProtocol.recorded.count == 1)
    }

    @Test func phoneRetriesOnlyTransientDiscoveryErrorsAndOnlyOnce() async throws {
        let fresh = try IdentityTests().fixture().encoded()
        let timeout = URLError.Code.timedOut.rawValue
        MockProtocol.prepare([(timeout, [:], Data()), (200, [:], fresh)])
        let selected = try await httpClient().discoverForPhoneSetup()
        #expect(selected.dotID == "fixture-dot" && MockProtocol.recorded.count == 2)
        MockProtocol.prepare([(401, [:], Data()), (200, [:], fresh)])
        await #expect(throws: DotError.http(401)) { try await httpClient().discoverForPhoneSetup() }
        #expect(MockProtocol.recorded.count == 1)
        MockProtocol.prepare([(timeout, [:], Data()), (timeout, [:], Data()), (200, [:], fresh)])
        await #expect(throws: URLError.self) { try await httpClient().discoverForPhoneSetup() }
        #expect(MockProtocol.recorded.count == 2)
    }

    @Test func waitingFollowsActualServerExpiryWithoutProbingOrRenewing() async throws {
        for seconds in [6, 180, 18_000, 100_000] {
            MockProtocol.prepare([try live(expires: Int(Date.now.timeIntervalSince1970) + seconds), (204, [:], Data())])
            let api = try client()
            let current = try await api.create(dot: dot(), offerSDP: "v=0", route: .edge)
            let first = try await api.waitingTicket(for: current)
            #expect(first.remainingMS <= seconds * 1000 && first.remainingMS > (seconds - 2) * 1000)
            #expect(first.renewAt == nil)
            for _ in 0..<3 {
                let wake = try await api.waitingTicket(for: current)
                #expect(wake.remainingMS <= first.remainingMS && wake.renewAt == nil)
                #expect(wake.expires <= first.expires + .milliseconds(1))
            }
            #expect(MockProtocol.recorded.count == 1)
            try await api.stop(current)
            await #expect(throws: DotError.callNotActive) { try await api.waitingTicket(for: current) }
        }
    }

    @Test func verificationAgingIsIndependentOfServerExpiry() async throws {
        MockProtocol.prepare([try live(), (204, [:], Data())])
        let api = try client()
        let current = try await api.create(dot: dot(), offerSDP: "v=0", route: .edge)
        let now = ContinuousClock.now
        let plan = try await api.waitingTicket(for: current, until: now + .seconds(45))
        #expect(plan.remainingMS > 45_000 && plan.renewAt == nil)
        let longer = try await api.waitingTicket(for: current, until: now + .seconds(80))
        #expect(longer.renewAt == longer.expires - .seconds(5))
        await #expect(throws: CancellationError.self) { try await api.waitingTicket(for: current, until: now) }
        await #expect(throws: DotError.callNotActive) { try await api.renewWaitingTicket(current) }
        try await api.stop(current)
        #expect(MockProtocol.recorded.count == 2)
    }

    @Test func renewsOnceWithoutActivatingAndKeepsClickTimeRefresh() async throws {
        for replace in [true, false] {
            let expiry = Int(Date.now.timeIntervalSince1970) + 5
            let id = replace ? "next" : "prepared", call = replace ? "live_next" : "live_fixture"
            MockProtocol.prepare([try live(expires: expiry), try live(replace ? 201 : 200, id: id, call: call, expires: expiry),
                                  try live(200, id: id, call: call), (204, [:], Data())])
            let api = try client()
            let initial = try await api.create(dot: dot(), offerSDP: "v=0", route: .edge)
            let end = ContinuousClock.now + .seconds(45)
            let first = try await api.waitingTicket(for: initial, until: end)
            #expect(first.renewAt != nil)
            let selected = try await api.renewWaitingTicket(initial)
            let second = try await api.waitingTicket(for: selected, until: end)
            #expect(second.renewAt == nil && selected.callID == call)
            #expect(try payload(MockProtocol.recorded[0]) == payload(MockProtocol.recorded[1]))
            await #expect(throws: DotError.callNotActive) { try await api.renewWaitingTicket(selected) }
            await #expect(throws: DotError.callNotActive) { try await api.takeBootstrap(for: selected) }
            #expect(MockProtocol.recorded.count == 2)
            if replace { await #expect(throws: DotError.callNotActive) { try await api.stop(initial) } }
            let active = try await api.refresh(selected)
            _ = try await api.takeBootstrap(for: active)
            try await api.stop(active)
            #expect(MockProtocol.recorded.count == 4)
            #expect(MockProtocol.recorded[2].url?.lastPathComponent == id)
            #expect(MockProtocol.recorded.last?.url?.path.hasSuffix("/" + call + "/stop") == true)
        }
    }

    @Test func invalidIdleRefreshCannotRetryOrActivateAndStillReleasesKnownCall() async throws {
        for reply in [try live(200, id: "foreign"), try live(200, expires: 1), (403, [:], Data())] {
            MockProtocol.prepare([try live(expires: Int(Date.now.timeIntervalSince1970) + 5), reply, (204, [:], Data())])
            let api = try client()
            let first = try await api.create(dot: dot(), offerSDP: "v=0", route: .edge)
            await #expect(throws: DotError.self) { try await api.renewWaitingTicket(first) }
            await #expect(throws: DotError.callNotActive) { try await api.renewWaitingTicket(first) }
            await #expect(throws: DotError.callNotActive) { try await api.activation(for: first, prepared: true) }
            try await api.stop(first)
            #expect(MockProtocol.recorded.count == 3)
        }
    }

    @Test func idleReservationExpiresWithEarlierDeadlineAndStopsWithoutBootstrap() async throws {
        MockProtocol.prepare([try live(expires: Int(Date.now.timeIntervalSince1970) + 6), (204, [:], Data())])
        let api = try client()
        let call = try await api.create(dot: dot(), offerSDP: "v=0", route: .edge)
        let now = ContinuousClock.now
        let capped = try await api.dialDeadline(for: call, verifiedUntil: now + .seconds(15))
        #expect(capped > now && capped <= now + .seconds(7))
        let earlier = now + .seconds(1)
        #expect(try await api.dialDeadline(for: call, verifiedUntil: earlier) == earlier)
        await #expect(throws: CancellationError.self) { try await api.dialDeadline(for: call, verifiedUntil: now) }
        try await api.stop(call, retryOnTimeout: true)
        let requests = MockProtocol.recorded
        #expect(requests.count == 2 && requests.last?.url?.path.hasSuffix("/stop") == true)
        #expect(try payload(requests[1]) == .object(["client_duration_ms": .number(0)]))
        #expect(await api.ownedConnection == nil)
        await #expect(throws: DotError.callNotActive) { try await api.takeBootstrap(for: call, direct: true) }
    }

    @Test func preparedFirstThenFreshDirectUseDistinctCallsAndOneStopEach() async throws {
        MockProtocol.prepare([try live(), try live(200), (200, [:], Data()),
                              try live(id: "second", call: "live_second"), (200, [:], Data())])
        let api = try client(policy: .watchDefault)
        let prepared = try await api.create(dot: dot(), offerSDP: "v=0", route: .edge)
        #expect(try await api.activation(for: prepared, prepared: true) == .overlap)
        let selected = try await api.refresh(prepared, replacementOffer: "v=0 alternative")
        _ = try await api.takeBootstrap(for: selected)
        try await api.stop(selected, retryOnTimeout: true)
        let direct = try await api.create(dot: dot(), offerSDP: "v=0 direct", route: .edge)
        #expect(direct.callID != prepared.callID)
        #expect(try await api.activation(for: direct, prepared: false) == .direct)
        _ = try await api.takeBootstrap(for: direct, direct: true)
        try await api.stop(direct, retryOnTimeout: true)
        let labels = MockProtocol.recorded.compactMap { $0.url.map(DotHTTPDiagnostics.label) }
        #expect(labels == ["edge_prepare", "edge_refresh", "call_stop", "edge_prepare", "call_stop"])
        #expect(await api.ownedConnection == nil)
    }

    @Test func authenticatedWarmupOnlyReadsPrimaryAndDoesNotAffectStop() async throws {
        DotHTTPDiagnostics.shared.reset()
        MockProtocol.prepare([try live(), (503, [:], Data()), (200, [:], Data())])
        let http = try httpClient(), api = DotVoiceAPI(http: http, stopPolicy: .watchDefault)
        let call = try await api.create(dot: dot(), offerSDP: "v=0", route: .edge)
        #expect(await http.warmAuthenticatedStopPool() == "rejected")
        #expect(await api.ownedConnection == call)
        try await api.stop(call, retryOnTimeout: true)
        let requests = MockProtocol.recorded
        try #require(requests.count == 3)
        #expect(requests[1].url?.path == "/backend-api/tbo/primary" && requests[1].httpMethod == "GET")
        #expect(requests[1].httpBody == nil && requests[1].httpBodyStream == nil)
        let hasAuth = requests[1].value(forHTTPHeaderField: "Authorization") != nil
        #expect(hasAuth)
        #expect(requests[2].httpMethod == "POST" && requests[2].url!.path.hasSuffix("/stop"))
        #expect(http.verificationTimings.isEmpty)
        #expect(DotHTTPDiagnostics.shared.snapshot.compactMap { $0["request"] as? String } == ["edge_prepare", "stop_pool_primary", "call_stop"])
        await #expect(throws: DotError.unsafeURL) {
            try await http.authenticatedRequest(EndpointPolicy.api, method: "POST", warmingStop: true)
        }
        #expect(MockProtocol.recorded.count == 3)
    }

    @Test func edgeUsesFreshTicketAndOriginalAnswerWithoutAttach() async throws {
        DotHTTPDiagnostics.shared.reset()
        MockProtocol.prepare([try live(), try live(200), (204, [:], Data())])
        let api = try client()
        let first = try await api.create(dot: dot(), offerSDP: "v=0", route: .edge)
        #expect(first.isLive && first.callID == "live_fixture")
        #expect(await api.usable(first) == false)
        await #expect(throws: DotError.callNotActive) { try await api.attach(first) }
        await #expect(throws: DotError.callAlreadyActive) { try await api.create(dot: dot(), offerSDP: "v=0") }
        let call = try await api.refresh(first)
        #expect(call == first)
        #expect(await api.usable(call))
        await #expect(throws: DotError.callNotActive) { try await api.refresh(first) }
        try await api.stop(call, retryOnTimeout: true, durationMS: 1234)
        #expect(await api.stopOutcome == .acknowledged)
        #expect(await api.usable(call) == false)
        let requests = MockProtocol.recorded
        #expect(requests.map { $0.url!.path } == ["/realtime/v1/voice/connections", "/realtime/v1/voice/connections/prepared",
                                                 "/backend-api/tbo/fixture-dot/voice/calls/live_fixture/stop"])
        #expect(requests.allSatisfy { $0.url?.host == "chatgpt.com" && $0.httpMethod == "POST" })
        let firstBody = try payload(requests[0])
        #expect(firstBody == .object([
            "app": .object(["product": .string("dot")]),
            "app_prewarm": .object(["timezone": .string(TimeZone.current.identifier), "dot_id": .string("fixture-dot")]),
            "transport": .object(["type": .string("webrtc"), "sdp": .string("v=0")])
        ]))
        #expect(try payload(requests[1]) == firstBody)
        #expect(try payload(requests[2]) == .object(["client_duration_ms": .number(1234)]))
        #expect(DotHTTPDiagnostics.shared.snapshot.compactMap { $0["request"] as? String } == ["edge_prepare", "edge_refresh", "call_stop"])
    }

    @Test func freshDirectCanBootstrapOnlyOnceWithoutRefresh() async throws {
        MockProtocol.prepare([try live(), (200, [:], Data())])
        let api = try client(policy: .watchDefault)
        let call = try await api.create(dot: dot(), offerSDP: "v=0", route: .edge)
        #expect(try await api.activation(for: call, prepared: false) == .direct)
        let frame = try await api.takeBootstrap(for: call, direct: true)
        #expect(try JSONValue.decode(frame)["event"]["type"].string == "application.call.bootstrap")
        await #expect(throws: DotError.callNotActive) { try await api.takeBootstrap(for: call, direct: true) }
        await #expect(throws: DotError.callNotActive) { try await api.refresh(call) }
        try await api.stop(call)
        #expect(MockProtocol.recorded.count == 2)
    }

    @Test func nearExpiryMustRefreshBeforeStartingICE() async throws {
        MockProtocol.prepare([try live(expires: Int(Date.now.timeIntervalSince1970) + 4), try live(200), (204, [:], Data())])
        let api = try client()
        let call = try await api.create(dot: dot(), offerSDP: "v=0", route: .edge)
        for prepared in [false, true] {
            #expect(try await api.activation(for: call, prepared: prepared) == .refreshFirst)
        }
        await #expect(throws: DotError.callNotActive) { try await api.takeBootstrap(for: call, direct: true) }
        _ = try await api.refresh(call)
        _ = try await api.takeBootstrap(for: call)
        try await api.stop(call)
    }

    @Test func overlappingRefreshSelectsOnlyTheMatchingPeerAndStopTarget() async throws {
        for replacing in [true, false] {
            let response = replacing ? try live(201, id: "replacement", call: "live_next", answer: "v=0\r\nm=audio new\r\n") : try live(200)
            MockProtocol.prepare([try live(), response, (204, [:], Data())])
            let api = try client()
            let first = try await api.create(dot: dot(), offerSDP: "v=0 old", route: .edge)
            #expect(try await api.activation(for: first, prepared: true) == .overlap)
            let winner = try await api.refresh(first, replacementOffer: "v=0 new")
            #expect(try payload(MockProtocol.recorded[1])["transport"]["sdp"].string == "v=0 new")
            #expect((winner.callID != first.callID) == replacing)
            #expect(winner.answerSDP.contains("new") == replacing)
            if replacing { await #expect(throws: DotError.callNotActive) { try await api.takeBootstrap(for: first) } }
            _ = try await api.takeBootstrap(for: winner)
            try await api.stop(winner)
            #expect(MockProtocol.recorded.count == 3)
            #expect(MockProtocol.recorded.last?.url?.path.hasSuffix("/" + winner.callID + "/stop") == true)
        }
    }

    @Test func changedAnswerOrInvalidReplacementCannotBootstrap() async throws {
        for response in [try live(200, answer: "v=0\r\nm=audio changed\r\n"), try live(201, call: "live_other"),
                         try live(201, id: "different")] {
            MockProtocol.prepare([try live(), response, (204, [:], Data())])
            let api = try client()
            let first = try await api.create(dot: dot(), offerSDP: "v=0 old", route: .edge)
            await #expect(throws: DotError.invalidResponse) { try await api.refresh(first, replacementOffer: "v=0 new") }
            let owned = try #require(await api.ownedConnection)
            await #expect(throws: DotError.callNotActive) { try await api.takeBootstrap(for: owned) }
            await #expect(throws: DotError.callNotActive) { try await api.takeBootstrap(for: owned, direct: true) }
            try await api.stop(owned)
        }
    }

    @Test func bootstrapUsesOnlyRefreshedDotSettingsOnceAndPreservesStop() async throws {
        for voice in ["fixture-voice", "invalid/voice", ""] {
            var primary = try IdentityTests().fixture().object!
            var profile = primary["profile"]!.object!
            profile["voice_preference"] = .string(voice)
            primary["profile"] = .object(profile)
            let selection = try DotIdentity(primary: .object(primary))
            MockProtocol.prepare([try live(), try live(201, id: "replacement", call: "live_new"), (204, [:], Data())])
            let api = try client()
            let first = try await api.create(dot: selection, offerSDP: "v=0", route: .edge)
            await #expect(throws: DotError.callNotActive) { try await api.takeBootstrap(for: first) }
            let current = try await api.refresh(first)
            await #expect(throws: DotError.callNotActive) { try await api.takeBootstrap(for: first) }
            let bootstrap = try await api.takeBootstrap(for: current)
            let sent = try payload(MockProtocol.recorded[1])
            #expect(sent["app"]["voice"].string == (voice == "fixture-voice" ? voice : nil))
            #expect(try JSONValue.decode(bootstrap) == .object([
                "type": .string("application.event"),
                "event": .object(["type": .string("application.call.bootstrap"),
                                  "app": sent["app"], "app_prewarm": sent["app_prewarm"]])
            ]))
            await #expect(throws: DotError.callNotActive) { try await api.takeBootstrap(for: current) }
            try await api.stop(current)
            #expect(MockProtocol.recorded.count == 3)
            #expect(MockProtocol.recorded.last?.url?.path.hasSuffix("/live_new/stop") == true)
        }
    }

    @Test func edgeReplacementChangesTheStopTarget() async throws {
        MockProtocol.prepare([try live(), try live(201, id: "new", call: "live_second"), (200, [:], Data())])
        let api = try client()
        let first = try await api.create(dot: dot(), offerSDP: "v=0", route: .edge)
        let other = try await api.refresh(first)
        #expect(await api.usable(first) == false)
        #expect(await api.usable(other))
        await #expect(throws: DotError.callNotActive) { try await api.stop(first) }
        try await api.stop(other)
        #expect(MockProtocol.recorded.last?.url?.path.hasSuffix("/live_second/stop") == true)
    }

    @Test func edgeUnknownAllocationNeverFallsBackOrAcceptsForeignPaths() async throws {
        for response in [try live(call: "live_a/b"), try live(call: "rtc_fake"), (503, [:], Data()), (200, [:], Data())] {
            MockProtocol.prepare([response])
            let api = try client()
            await #expect(throws: DotError.self) { try await api.create(dot: dot(), offerSDP: "v=0", route: .edge) }
            #expect(await api.allocationNeedsReconciliation)
            await #expect(throws: DotError.callAlreadyActive) { try await api.create(dot: dot(), offerSDP: "v=0") }
            #expect(MockProtocol.recorded.count == 1)
        }
        for id in ["unsafe/path", "unsafe#fragment", "live_x\n", "live_../stop", "live_%2F", "live_", "rtc_\n"] {
            let api = try client()
            await #expect(throws: DotError.invalidResponse) { try await api.stopRecovered(dotID: "fixture-dot", callID: id) }
        }
    }

    @Test func edgeBadTicketRetainsKnownTargetForCleanupOnly() async throws {
        for response in [try live(id: "../bad"), try live(expires: 1), try live(answer: "v=0") ] {
            MockProtocol.prepare([response, (204, [:], Data())])
            let api = try client()
            await #expect(throws: DotError.invalidResponse) { try await api.create(dot: dot(), offerSDP: "v=0", route: .edge) }
            let call = try #require(await api.ownedConnection)
            #expect(await api.usable(call) == false)
            await #expect(throws: DotError.callNotActive) { try await api.refresh(call) }
            try await api.stop(call)
            #expect(MockProtocol.recorded.count == 2)
        }
    }

    @Test func edgeRejectsMismatchedRefreshAndDoesNotAttach() async throws {
        for current in [try live(200, id: "changed"), try live(200, call: "live_other")] {
            MockProtocol.prepare([try live(), current, (200, [:], Data())])
            let api = try client()
            let first = try await api.create(dot: dot(), offerSDP: "v=0", route: .edge)
            await #expect(throws: DotError.invalidResponse) { try await api.refresh(first) }
            #expect(await api.usable(first) == false)
            #expect(await api.allocationNeedsReconciliation)
            try await api.stop(first)
            #expect(MockProtocol.recorded.last?.url?.path.hasSuffix("/live_fixture/stop") == true)
        }
    }

    @Test func edgeRefreshRejectionCannotReuseInitialAnswer() async throws {
        for response in [(403, [:], Data()), try live(200, expires: 1)] {
            MockProtocol.prepare([try live(), response, (200, [:], Data())])
            let api = try client()
            let first = try await api.create(dot: dot(), offerSDP: "v=0", route: .edge)
            await #expect(throws: DotError.self) { try await api.refresh(first) }
            #expect(await api.usable(first) == false)
            await #expect(throws: DotError.callNotActive) { try await api.refresh(first) }
            try await api.stop(first)
            #expect(MockProtocol.recorded.count == 3)
        }
    }

    @Test func edgeRejectsUnauthorizedWithoutAdditionalRequests() async throws {
        for code in [401, 403] {
            MockProtocol.prepare([(code, [:], Data())])
            let api = try client()
            await #expect(throws: DotError.http(code)) { try await api.create(dot: dot(), offerSDP: "v=0", route: .edge) }
            #expect(await api.allocationNeedsReconciliation == false)
            #expect(MockProtocol.recorded.count == 1)
        }
    }

    @Test func edgeRouteMissingIsDifferentFromStopAcknowledgedAndGeneric404() async throws {
        let missing = Data(#"{"detail":"Voice call not found or routing expired"}"#.utf8)
        MockProtocol.prepare([try live(), (404, [:], Data()), (404, [:], missing), (404, [:], missing)])
        let api = try client()
        let first = try await api.create(dot: dot(), offerSDP: "v=0", route: .edge)
        await #expect(throws: DotError.http(404)) { try await api.stop(first) }
        #expect(await api.ownedConnection == first)
        try await api.stop(first)
        #expect(await api.stopOutcome == .routeMissing)
        #expect(await api.ownedConnection == nil)
        let recovery = try client()
        try await recovery.stopRecovered(dotID: "fixture-dot", callID: first.callID)
        #expect(await recovery.stopOutcome == .routeMissing)
        #expect(Set(MockProtocol.recorded.suffix(3).map(\.url)).count == 1)
    }

    @Test func edgeRoutesOnlyAllowPOSTOnTheFixedEndpoint() throws {
        let base = "https://chatgpt.com/realtime/v1/voice/connections"
        for invalid in [base + "/../other", base + "/a?b", base + "/a#b", base + "/a/b", base + "/a%2Fb",
                        base + "/", "https://codex-cloud-backend.chatgpt.com/realtime/v1/voice/connections"] {
            #expect(throws: DotError.unsafeURL) { try EndpointPolicy.validateVoiceRequest(URL(string: invalid)!, method: "POST") }
        }
        #expect(throws: DotError.unsafeURL) { try EndpointPolicy.validateVoiceRequest(URL(string: base)!, method: "GET") }
    }

    @Test func createAttachStopUseDotAndFixedOrigin() async throws {
        MockProtocol.prepare([created, (200, [:], Data()), (200, [:], Data())])
        let api = try client()
        let call = try await api.create(dot: dot(), offerSDP: "v=0\r\n")
        try await api.attach(call)
        try await api.stop(call)
        #expect(await api.ownedConnection == nil)
        let requests = MockProtocol.recorded
        #expect(requests.map { $0.url!.host } == ["chatgpt.com", "chatgpt.com", "chatgpt.com"])
        #expect(requests.map { $0.url!.path } == ["/backend-api/tbo/fixture-dot/voice/calls", "/backend-api/tbo/fixture-dot/voice/calls/rtc_fixture/attach", "/backend-api/tbo/fixture-dot/voice/calls/rtc_fixture/stop"])
        #expect(requests.allSatisfy { $0.httpMethod == "POST" })
    }

    @Test func independentStopOnlyChangesTheStopRequest() async throws {
        DotHTTPDiagnostics.shared.reset()
        MockProtocol.prepare([created, (204, [:], Data()), (200, [:], Data())])
        let api = try client(policy: .watchIsolated)
        let call = try await api.create(dot: dot(), offerSDP: "v=0")
        try await api.attach(call)
        try await api.stop(call, retryOnTimeout: true)
        let entries = DotHTTPDiagnostics.shared.snapshot
        #expect(entries.compactMap { $0["request"] as? String } == ["call_create", "call_attach", "call_stop"])
        #expect(entries.compactMap { $0["session_kind"] as? String } == ["isolated"])
        #expect(entries.compactMap { $0["budget_ms"] as? Int } == [5000])
        #expect(await api.ownedConnection == nil)
    }

    @Test func watchDefaultUsesStandardPoolAndKeepsDeadline() async throws {
        let policy = DotStopPolicy.watchDefault
        #expect(policy.retryDelay == .milliseconds(500))
        #expect(policy.retryDeadline == .seconds(5) && policy.retryIsolated)
        DotHTTPDiagnostics.shared.reset()
        MockProtocol.prepare([created, (204, [:], Data()), (204, [:], Data())])
        let api = try client(policy: policy)
        let call = try await api.create(dot: dot(), offerSDP: "v=0")
        try await api.attach(call)
        try await api.stop(call, retryOnTimeout: true)
        let entries = DotHTTPDiagnostics.shared.snapshot
        #expect(entries.compactMap { $0["budget_ms"] as? Int } == [15000])
        #expect(entries.compactMap { $0["session_kind"] as? String } == ["standard"])
        #expect(entries.compactMap { $0["automatic_retry"] as? Bool } == [false])
        #expect(await api.ownedConnection == nil)
    }

    @Test func extendedRecoveryUsesStandardSessionAndDoesNotRetryUnauthorizedStop() async throws {
        DotHTTPDiagnostics.shared.reset()
        MockProtocol.prepare([(401, [:], Data())])
        let api = try client(policy: .watchExtended)
        await #expect(throws: DotError.http(401)) {
            try await api.stopRecovered(dotID: "fixture-dot", callID: "rtc_fixture", retryOnTimeout: true)
        }
        let entries = DotHTTPDiagnostics.shared.snapshot
        #expect(entries.count == 1)
        #expect(entries.first?["session_kind"] as? String == "standard")
        #expect(entries.first?["budget_ms"] as? Int == 15000)
    }

    @Test func staleConnectionRetriesOnlyTheSameStopOnce() async throws {
        for code: URLError.Code in [.networkConnectionLost, .cannotConnectToHost] {
            DotHTTPDiagnostics.shared.reset()
            MockProtocol.prepare([(code.rawValue, [:], Data()), (200, [:], Data())])
            let api = try client(policy: .watchDefault)
            try await api.stopRecovered(dotID: "fixture-dot", callID: "live_fixture", retryOnTimeout: true)
            let requests = MockProtocol.recorded
            #expect(requests.count == 2 && requests.first?.url == requests.last?.url)
            #expect(DotHTTPDiagnostics.shared.snapshot.compactMap { $0["session_kind"] as? String } == ["standard", "isolated"])
        }
    }

    @Test func stopTimeoutBacksOffBeforeOneIsolatedRetry() async throws {
        DotHTTPDiagnostics.shared.reset()
        MockProtocol.prepare([created, (409, [:], Data())], stallNextStop: true)
        let policy = DotStopPolicy(deadline: .milliseconds(150), isolated: false,
                                   retryDeadline: .seconds(1), retryIsolated: true, retryDelay: .milliseconds(100))
        let api = try client(policy: policy)
        let call = try await api.create(dot: dot(), offerSDP: "v=0")
        try await api.stop(call, retryOnTimeout: true)
        let entries = DotHTTPDiagnostics.shared.snapshot.filter { $0["request"] as? String == "call_stop" }
        #expect(entries.compactMap { $0["session_kind"] as? String } == ["standard", "isolated"])
        #expect(entries.compactMap { $0["budget_ms"] as? Int } == [150, 1000])
        #expect(entries.compactMap { $0["timeout_source"] as? String } == ["app_deadline"])
        let start = try #require(entries.first?["started_ms"] as? Int)
        let duration = try #require(entries.first?["elapsed_ms"] as? Int)
        let second = try #require(entries.last?["started_ms"] as? Int)
        #expect(second - start - duration >= 95)
        #expect(Set(MockProtocol.recorded.suffix(2).map { $0.url }).count == 1)
        #expect(await api.ownedConnection == nil)
    }

    @Test func cancellationDuringBackoffRetainsOwnershipAndDoesNotSendAnotherStop() async throws {
        MockProtocol.prepare([created, (204, [:], Data())], stallNextStop: true)
        let policy = DotStopPolicy(deadline: .milliseconds(100), isolated: true,
                                   retryDeadline: .seconds(1), retryIsolated: true, retryDelay: .seconds(2))
        let api = try client(policy: policy)
        let call = try await api.create(dot: dot(), offerSDP: "v=0")
        let stop = Task { try await api.stop(call, retryOnTimeout: true) }
        try await Task.sleep(for: .milliseconds(300))
        await #expect(throws: DotError.callNotActive) { try await api.stop(call) }
        stop.cancel()
        await #expect(throws: CancellationError.self) { try await stop.value }
        #expect(MockProtocol.recorded.count == 2)
        #expect(await api.ownedConnection == call)
        try await api.stop(call)
        #expect(await api.ownedConnection == nil)
    }

    @Test func failedStopRetainsOwnershipAndBlocksSecondCall() async throws {
        MockProtocol.prepare([created, (503, [:], Data()), (200, [:], Data())])
        let api = try client()
        let call = try await api.create(dot: dot(), offerSDP: "v=0\r\n")
        await #expect(throws: DotError.http(503)) { try await api.stop(call) }
        #expect(await api.ownedConnection == call)
        await #expect(throws: DotError.callAlreadyActive) { try await api.create(dot: dot(), offerSDP: "v=0\r\n") }
        try await api.stop(call)
        #expect(await api.ownedConnection == nil)
    }

    @Test func timedOutWatchStopRetainsCallAndAllowsExplicitRetry() async throws {
        MockProtocol.prepare([created, (204, [:], Data())], stallNextStop: true)
        let api = try client(stopDeadline: .milliseconds(150))
        let call = try await api.create(dot: dot(), offerSDP: "v=0\r\n")
        do {
            try await api.stop(call)
            Issue.record("A stalled stop must not be treated as success")
        } catch {
            #expect((error as? URLError)?.code == .timedOut)
        }
        #expect(await api.ownedConnection == call)
        await #expect(throws: DotError.callAlreadyActive) {
            try await api.create(dot: dot(), offerSDP: "v=0\r\n")
        }
        #expect(MockProtocol.recorded.count == 2)
        try await api.stop(call)
        #expect(await api.ownedConnection == nil)
        #expect(MockProtocol.recorded.count == 3)
    }

    @Test func timedOutRecoveredWatchStopCanRetrySameCallWithoutAllocation() async throws {
        MockProtocol.prepare([(204, [:], Data())], stallNextStop: true)
        let api = try client(stopDeadline: .milliseconds(150))
        do {
            try await api.stopRecovered(dotID: "fixture-dot", callID: "rtc_fixture")
            Issue.record("A stalled recovered stop must not be treated as success")
        } catch {
            #expect((error as? URLError)?.code == .timedOut)
        }
        try await api.stopRecovered(dotID: "fixture-dot", callID: "rtc_fixture")
        #expect(MockProtocol.recorded.count == 2)
        #expect(MockProtocol.recorded.allSatisfy { $0.url?.path.hasSuffix("/rtc_fixture/stop") == true })
    }

    @Test func watchRetriesOnlyTheKnownStopAndLogsBothDurations() async throws {
        DotHTTPDiagnostics.shared.reset()
        MockProtocol.prepare([created, (409, ["Via": "private_header"], Data("private_body".utf8))], stallNextStop: true)
        let api = try client(stopDeadline: .milliseconds(150))
        let call = try await api.create(dot: dot(), offerSDP: "v=0\r\n")
        try await api.stop(call, retryOnTimeout: true)
        #expect(await api.ownedConnection == nil)
        let requests = MockProtocol.recorded
        #expect(requests.count == 3)
        #expect(requests.suffix(2).allSatisfy { $0.url?.path.hasSuffix("/rtc_fixture/stop") == true })
        let log = DotHTTPDiagnostics.shared.snapshot
        let stops = log.filter { $0["request"] as? String == "call_stop" }
        #expect(stops.compactMap { $0["automatic_retry"] as? Bool } == [false, true])
        #expect(stops.first?["error"] as? String == "network_-1001")
        #expect(stops.last?["status"] as? Int == 409)
        #expect(stops.compactMap { $0["elapsed_ms"] as? Int }.count == 2)
        let text = String(decoding: try JSONSerialization.data(withJSONObject: log), as: UTF8.self)
        #expect(!text.contains("private_") && !text.contains("rtc_fixture") && !text.contains("fixture-dot"))
    }

    @Test func watchStopsAfterTwoTimeoutsAndKeepsOwnershipUntilManualRetry() async throws {
        MockProtocol.prepare([created, (204, [:], Data())], stallCount: 2)
        let api = try client(stopDeadline: .milliseconds(150))
        let call = try await api.create(dot: dot(), offerSDP: "v=0\r\n")
        await #expect(throws: URLError.self) { try await api.stop(call, retryOnTimeout: true) }
        #expect(MockProtocol.recorded.count == 3)
        #expect(await api.ownedConnection == call)
        await #expect(throws: DotError.callAlreadyActive) { try await api.create(dot: dot(), offerSDP: "v=0\r\n") }
        try await api.stop(call)
        #expect(await api.ownedConnection == nil)
    }

    @Test func watchRecoveryRetriesTimeoutButNeverRetriesAuthorizationFailure() async throws {
        MockProtocol.prepare([(401, [:], Data()), (200, [:], Data())], stallNextStop: true)
        let api = try client(stopDeadline: .milliseconds(150))
        await #expect(throws: DotError.http(401)) {
            try await api.stopRecovered(dotID: "fixture-dot", callID: "rtc_fixture", retryOnTimeout: true)
        }
        #expect(MockProtocol.recorded.count == 2)
        #expect(MockProtocol.recorded.allSatisfy { $0.url?.path.hasSuffix("/rtc_fixture/stop") == true })
    }

    @Test func callAlreadyGoneOnServerCountsAsStopped() async throws {
        MockProtocol.prepare([created, (409, [:], Data()), (404, [:], Data()), (410, [:], Data())])
        let api = try client()
        let call = try await api.create(dot: dot(), offerSDP: "v=0\r\n")
        try await api.stop(call)
        #expect(await api.ownedConnection == nil)
        try await api.stopRecovered(dotID: "fixture-dot", callID: "rtc_fixture")
        try await api.stopRecovered(dotID: "fixture-dot", callID: "rtc_fixture")
    }

    @Test func failedAttachStillCanBeStopped() async throws {
        MockProtocol.prepare([created, (401, [:], Data()), (200, [:], Data())])
        let api = try client()
        let call = try await api.create(dot: dot(), offerSDP: "v=0\r\n")
        await #expect(throws: DotError.http(401)) { try await api.attach(call) }
        try await api.stop(call)
    }

    @Test func duplicateAttachDoesNotCreateAnotherRequest() async throws {
        MockProtocol.prepare([created, (200, [:], Data()), (200, [:], Data())])
        let api = try client()
        let call = try await api.create(dot: dot(), offerSDP: "v=0\r\n")
        try await api.attach(call)
        try await api.attach(call)
        #expect(MockProtocol.recorded.count == 2)
        try await api.stop(call)
    }

    @Test func invalidLocationCannotBecomeAnAuthenticatedPath() {
        #expect(throws: DotError.invalidResponse) {
            try DotVoiceConnection(dotID: "fixture-dot", location: "https://evil.test/../../credentials", answer: Data("v=0".utf8))
        }
    }

    @Test func unknownEventDoesNotTriggerAnAction() throws {
        #expect(try DotVoiceEvent(data: Data("{\"type\":\"approval.requested\",\"id\":\"fixture\"}".utf8)) == .unknown)
        #expect(try DotVoiceEvent(data: Data("{\"type\":\"session.started\"}".utf8)) == .sessionStarted)
    }

    @Test func malformedAllocationBlocksSilentDuplicateRetry() async throws {
        MockProtocol.prepare([(201, [:], Data("unrecognized".utf8))])
        let api = try client()
        await #expect(throws: DotError.invalidResponse) { try await api.create(dot: dot(), offerSDP: "v=0\r\n") }
        #expect(await api.allocationNeedsReconciliation)
        await #expect(throws: DotError.callAlreadyActive) { try await api.create(dot: dot(), offerSDP: "v=0\r\n") }
        #expect(MockProtocol.recorded.count == 1)
    }

    @Test func rejectedAuthorizationDoesNotMarkAnAllocationAsUncertain() async throws {
        MockProtocol.prepare([(401, [:], Data())])
        let api = try client()
        await #expect(throws: DotError.http(401)) { try await api.create(dot: dot(), offerSDP: "v=0\r\n") }
        #expect(await api.allocationNeedsReconciliation == false)
    }

    @Test func serverFailureCannotProveAllocationDidNotOccur() async throws {
        MockProtocol.prepare([(503, [:], Data())])
        let api = try client()
        await #expect(throws: DotError.http(503)) { try await api.create(dot: dot(), offerSDP: "v=0\r\n") }
        #expect(await api.allocationNeedsReconciliation)
    }

    @Test func recoveredStopUsesFixedOriginAndCanRetryWithoutAllocating() async throws {
        MockProtocol.prepare([(503, [:], Data()), (204, [:], Data())])
        let api = try client()
        await #expect(throws: DotError.http(503)) { try await api.stopRecovered(dotID: "fixture-dot", callID: "rtc_fixture") }
        try await api.stopRecovered(dotID: "fixture-dot", callID: "rtc_fixture")
        #expect(MockProtocol.recorded.count == 2)
        #expect(MockProtocol.recorded.allSatisfy { $0.url?.absoluteString == "https://chatgpt.com/backend-api/tbo/fixture-dot/voice/calls/rtc_fixture/stop" })
        #expect(await api.ownedConnection == nil)
    }

    @Test func recoveredStopRejectsUnsafeTargetsAndAnActiveAllocation() async throws {
        MockProtocol.prepare([created])
        let api = try client()
        await #expect(throws: DotError.invalidResponse) { try await api.stopRecovered(dotID: "../credentials", callID: "rtc_fixture") }
        _ = try await api.create(dot: dot(), offerSDP: "v=0\r\n")
        await #expect(throws: DotError.invalidResponse) { try await api.stopRecovered(dotID: "fixture-dot", callID: "rtc_fixture") }
        #expect(MockProtocol.recorded.count == 1)
    }
}
