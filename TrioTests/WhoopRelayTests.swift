import Foundation
import Swinject
import Testing
@testable import Trio

private final class MockRelayURLProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    nonisolated(unsafe) static var requestCount = 0

    static func reset() {
        lock.lock()
        handler = nil
        requestCount = 0
        lock.unlock()
    }

    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requestCount += 1
        let currentHandler = Self.handler
        Self.lock.unlock()

        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        do {
            let (response, data) = try currentHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("Private WHOOP cloud relay", .serialized) struct WhoopRelayTests {
    private let validHost = "mark-e-whoop-relay.example-team.workers.dev"
    private let validKey = String(repeating: "Ab12_-xy", count: 8) // 64 valid chars

    private func makeClient(nowBox: LockIsolatedDate) -> WhoopRelayClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockRelayURLProtocol.self]
        let access = WhoopRelayAccess(validHost, validKey)!
        return WhoopRelayClient(
            configuration: config,
            accessProvider: { access },
            nowProvider: { nowBox.value }
        )
    }

    private func httpResponse(
        path: String,
        status: Int,
        headers: [String: String] = [:]
    ) -> HTTPURLResponse {
        HTTPURLResponse(
            url: URL(string: "https://\(validHost)/\(path)")!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
    }

    @Test("Access validation accepts valid workers.dev hosts and keys and rejects unsafe inputs") func validatesAddressAndKey() throws {
        let withSchemeAndSlash = try #require(WhoopRelayAccess("  https://\(validHost)/  ", " \(validKey) "))
        #expect(withSchemeAndSlash.host == validHost)
        #expect(withSchemeAndSlash.key == validKey)

        let bare = try #require(WhoopRelayAccess(validHost.uppercased(), String(repeating: "a", count: 43)))
        #expect(bare.host == validHost)

        for badHost in [
            "",
            "http://\(validHost)",
            "\(validHost).attacker.invalid",
            "\(validHost):8443",
            "\(validHost)/callback",
            "\(validHost)?a=1",
            "\(validHost)#frag",
            "user@\(validHost)",
            "mac.tailnet.ts.net",
            "workers.dev"
        ] {
            #expect(WhoopRelayAccess(badHost, validKey) == nil)
        }

        for badKey in [
            "",
            String(repeating: "a", count: 42),
            String(repeating: "a", count: 129),
            String(repeating: "a", count: 43) + "+",
            String(repeating: "a", count: 43) + "/",
            String(repeating: "a", count: 43) + "="
        ] {
            #expect(WhoopRelayAccess(validHost, badKey) == nil)
        }
    }

    @Test(
        "429 forwards Retry-After and JSON delay, enforces local cooldown even on bypassCache, and clears on expiry"
    ) func rateLimitCooldownAndExpiry() async throws {
        MockRelayURLProtocol.reset()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let now = LockIsolatedDate(start)
        let client = makeClient(nowBox: now)

        let retryAt = start.addingTimeInterval(180)
        let retryAtISO = ISO8601DateFormatter().string(from: retryAt)
        MockRelayURLProtocol.handler = { req in
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer \(validKey)")
            let body = """
            {"error":"rate_limited","message":"WHOOP rate limit reached.","retryAfterSeconds":180,"retryAt":"\(retryAtISO)"}
            """
            return (
                httpResponse(path: "recovery", status: 429, headers: ["Retry-After": "45"]),
                Data(body.utf8)
            )
        }

        do {
            _ = try await client.request(.recovery, bypassCache: true)
            Issue.record("Expected rateLimited error")
        } catch let WhoopRelayError.rateLimited(actualRetryAt, message) {
            #expect(abs(actualRetryAt.timeIntervalSince(retryAt)) < 1)
            #expect(message.contains("WHOOP rate limit reached"))
            #expect(!message.contains(validKey))
        }
        #expect(MockRelayURLProtocol.requestCount == 1)

        // Second call within cooldown (even with bypassCache: true) must NOT hit network.
        now.value = start.addingTimeInterval(60)
        do {
            _ = try await client.request(.recovery, bypassCache: true)
            Issue.record("Expected local cooldown rejection")
        } catch let WhoopRelayError.rateLimited(actualRetryAt, _) {
            #expect(abs(actualRetryAt.timeIntervalSince(retryAt)) < 1)
        }
        #expect(MockRelayURLProtocol.requestCount == 1)

        // Past retryAt, the next call hits network and succeeds.
        now.value = start.addingTimeInterval(181)
        MockRelayURLProtocol.handler = { _ in
            (
                httpResponse(path: "recovery", status: 200),
                Data(#"{"night":"2026-12-30T05:00:00Z","scoreState":"SCORED","values":{},"normal":{}}"#.utf8)
            )
        }
        let data = try await client.request(.recovery)
        #expect(!data.isEmpty)
        #expect(MockRelayURLProtocol.requestCount == 2)
    }

    @Test(
        "503 with Retry-After enforces cooldown while 503 without Retry-After maps to unavailable"
    ) func serviceUnavailableHandling() async throws {
        MockRelayURLProtocol.reset()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let now = LockIsolatedDate(start)
        let client = makeClient(nowBox: now)

        MockRelayURLProtocol.handler = { _ in
            (
                httpResponse(path: "workouts", status: 503, headers: ["Retry-After": "90"]),
                Data(#"{"error":"upstream_unavailable","message":"WHOOP unavailable."}"#.utf8)
            )
        }

        do {
            _ = try await client.request(.workouts)
            Issue.record("Expected rateLimited on 503 with Retry-After")
        } catch let WhoopRelayError.rateLimited(retryAt, _) {
            #expect(abs(retryAt.timeIntervalSince(start.addingTimeInterval(90))) < 1)
        }
        #expect(await client.cachedBlockUntil(for: .workouts) != nil)

        await client.reset()
        MockRelayURLProtocol.handler = { _ in
            (
                httpResponse(path: "recovery", status: 503),
                Data(#"{"error":"configuration","message":"Relay is not configured."}"#.utf8)
            )
        }
        do {
            _ = try await client.request(.recovery)
            Issue.record("Expected unavailable on 503 without Retry-After")
        } catch let WhoopRelayError.unavailable(message) {
            #expect(message == "Relay is not configured.")
        }
        #expect(await client.cachedBlockUntil(for: .recovery) == nil)
    }

    @Test("Non-SCORED recovery cache expires within 120s while SCORED recovery and workouts cache for 900s") func cacheTTLRules(
    ) async throws {
        MockRelayURLProtocol.reset()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let now = LockIsolatedDate(start)
        let client = makeClient(nowBox: now)

        MockRelayURLProtocol.handler = { _ in
            (
                httpResponse(path: "recovery", status: 200),
                Data(#"{"night":"2026-12-30T05:00:00Z","scoreState":"PENDING_SCORE","values":{},"normal":{}}"#.utf8)
            )
        }

        _ = try await client.request(.recovery)
        #expect(MockRelayURLProtocol.requestCount == 1)

        // Within 120s -> still cached.
        now.value = start.addingTimeInterval(60)
        _ = try await client.request(.recovery)
        #expect(MockRelayURLProtocol.requestCount == 1)

        // Past 120s -> cache expired, fetches SCORED response.
        now.value = start.addingTimeInterval(121)
        MockRelayURLProtocol.handler = { _ in
            (
                httpResponse(path: "recovery", status: 200),
                Data(#"{"night":"2026-12-30T05:00:00Z","scoreState":"SCORED","values":{"recoveryScore":72},"normal":{}}"#.utf8)
            )
        }
        _ = try await client.request(.recovery)
        #expect(MockRelayURLProtocol.requestCount == 2)

        // SCORED response stays cached for 900s (so +600s still hits cache).
        now.value = start.addingTimeInterval(721)
        _ = try await client.request(.recovery)
        #expect(MockRelayURLProtocol.requestCount == 2)

        // Past 900s from the SCORED response -> fetches again.
        now.value = start.addingTimeInterval(121 + 901)
        _ = try await client.request(.recovery)
        #expect(MockRelayURLProtocol.requestCount == 3)

        // Workouts cache for 900s and bypassCache forces a fetch.
        MockRelayURLProtocol.handler = { _ in
            (
                httpResponse(path: "workouts", status: 200),
                Data(#"{"records":[],"fetched":"2026-12-30T05:00:00Z","strain":10.2,"cycleStart":"2026-12-30T00:00:00Z"}"#.utf8)
            )
        }
        _ = try await client.request(.workouts)
        #expect(MockRelayURLProtocol.requestCount == 4)
        now.value = now.value.addingTimeInterval(600)
        _ = try await client.request(.workouts)
        #expect(MockRelayURLProtocol.requestCount == 4)
        _ = try await client.request(.workouts, bypassCache: true)
        #expect(MockRelayURLProtocol.requestCount == 5)
    }

    @Test(
        "401, 403, 404, 429, 503, and transport failures map accurately in WhoopRecoveryReader without Tailscale text or secret leaks"
    ) func readerAndServiceMacNoteMapping() async throws {
        MockRelayURLProtocol.reset()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let now = LockIsolatedDate(start)
        let client = makeClient(nowBox: now)
        let reader = WhoopRecoveryReader(relayClient: client, relayEnabled: { true })

        // 401 -> relayAuthRequired
        MockRelayURLProtocol.handler = { _ in (httpResponse(path: "recovery", status: 401), Data()) }
        let auth401 = await reader.askMac(nil, force: true)
        if case let .relayAuthRequired(msg) = auth401 {
            #expect(msg.contains("Sign in to WHOOP"))
            #expect(!msg.contains("Tailscale"))
            #expect(!msg.contains(validKey))
        } else {
            Issue.record("Expected relayAuthRequired for 401, got \(auth401)")
        }

        // 403 -> relayAuthRequired
        MockRelayURLProtocol.handler = { _ in (httpResponse(path: "recovery", status: 403), Data()) }
        let auth403 = await reader.askMac(nil, force: true)
        if case let .relayAuthRequired(msg) = auth403 {
            #expect(msg.contains("relay key"))
            #expect(!msg.contains("Tailscale"))
            #expect(!msg.contains(validKey))
        } else {
            Issue.record("Expected relayAuthRequired for 403, got \(auth403)")
        }

        // 404 -> relayUnavailable
        MockRelayURLProtocol.handler = { _ in (httpResponse(path: "recovery", status: 404), Data()) }
        let notFound = await reader.askMac(nil, force: true)
        if case let .relayUnavailable(msg) = notFound {
            #expect(!msg.contains("Tailscale"))
            #expect(!msg.contains(validKey))
        } else {
            Issue.record("Expected relayUnavailable for 404, got \(notFound)")
        }

        // 503 without Retry-After -> relayUnavailable
        MockRelayURLProtocol.handler = { _ in (httpResponse(path: "recovery", status: 503), Data()) }
        let unavail = await reader.askMac(nil, force: true)
        if case let .relayUnavailable(msg) = unavail {
            #expect(!msg.contains("Tailscale"))
            #expect(!msg.contains(validKey))
        } else {
            Issue.record("Expected relayUnavailable for 503, got \(unavail)")
        }

        // Transport failure -> relayUnavailable (never .unreachable)
        MockRelayURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        let netErr = await reader.askMac(nil, force: true)
        if case let .relayUnavailable(msg) = netErr {
            #expect(!msg.contains("Tailscale"))
            #expect(!msg.contains(validKey))
        } else {
            Issue.record("Expected relayUnavailable for transport failure, got \(netErr)")
        }

        // 429 -> rateLimited
        MockRelayURLProtocol.handler = { _ in
            (
                httpResponse(path: "recovery", status: 429, headers: ["Retry-After": "120"]),
                Data(#"{"error":"rate_limited","message":"Too many WHOOP requests."}"#.utf8)
            )
        }
        let limited = await reader.askMac(nil, force: true)
        if case let .rateLimited(retryAt, message) = limited {
            #expect(abs(retryAt.timeIntervalSince(start.addingTimeInterval(120))) < 1)
            #expect(message.contains("Too many WHOOP requests"))
            let note = try #require(limited.note(now: start))
            #expect(note.contains("Try again after"))
            #expect(!note.contains("Tailscale"))
            #expect(!note.contains(validKey))
        } else {
            Issue.record("Expected rateLimited for 429, got \(limited)")
        }
    }

    @Test("WhoopService surfaces relay macNote even with fresh recovery and resets throttle on reconnect")
    @MainActor func serviceSurfacesMacNoteAndResetsThrottle() async throws {
        MockRelayURLProtocol.reset()
        let nowDate = Date()
        let clock = LockIsolatedDate(nowDate)
        let client = makeClient(nowBox: clock)
        let reader = WhoopRecoveryReader(relayClient: client, relayEnabled: { true })

        let suite = "whoop.relay.service.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let service = WhoopService(resolver: Assembler([]).resolver, defaults: defaults, recoveryReader: reader)
        let nightISO = ISO8601DateFormatter().string(from: nowDate.addingTimeInterval(-3600))
        MockRelayURLProtocol.handler = { _ in
            let json = """
            {"night":"\(nightISO)","scoreState":"SCORED",
             "values":{"recoveryScore":64,"hrvMs":70,"restingHeartRate":52,"respiratoryRate":14.5,"oxygenPercent":97,"skinTempC":33.1,"sleepHours":7.4},
             "normal":{"recoveryScore":60,"hrvMs":68,"restingHeartRate":53,"respiratoryRate":14.5,"oxygenPercent":96,"skinTempC":33.0,"sleepHours":7.2}}
            """
            return (httpResponse(path: "recovery", status: 200), Data(json.utf8))
        }

        await service.readRecovery(at: nowDate, force: true)
        #expect(service.recovery?.source == .whoop)
        #expect(service.recovery?.recoveryScore == 64)
        #expect(service.macNote == nil)

        // Manual refresh hits 429 -> fresh score stays, AND macNote surfaces the rate-limit message!
        MockRelayURLProtocol.handler = { _ in
            (
                httpResponse(path: "recovery", status: 429, headers: ["Retry-After": "90"]),
                Data(#"{"error":"rate_limited","message":"WHOOP rate limit reached."}"#.utf8)
            )
        }
        await service.readRecovery(at: nowDate.addingTimeInterval(10), force: true)
        #expect(service.recovery?.recoveryScore == 64)
        let note = try #require(service.macNote)
        #expect(note.contains("WHOOP rate limit reached"))
        #expect(!note.contains("Tailscale"))
        #expect(!note.contains(validKey))

        // resetRelayRecoveryState clears macAnswer and allows immediate non-forced retry after cooldown reset.
        await client.reset()
        service.resetRelayRecoveryState()
        #expect(service.macNote == nil)
        MockRelayURLProtocol.handler = { _ in
            (httpResponse(path: "recovery", status: 401), Data())
        }
        await service.readRecovery(at: nowDate.addingTimeInterval(15), force: false)
        #expect(service.macNote?.contains("Sign in to WHOOP") == true)
    }
}

private final class LockIsolatedDate: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Date

    init(_ initial: Date) {
        storage = initial
    }

    var value: Date {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }
}
