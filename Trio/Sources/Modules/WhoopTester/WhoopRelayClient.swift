import Foundation
import Security
import SwiftUI

/// Device-only access credential for the private Cloudflare Worker WHOOP relay,
/// separate from WHOOP's OAuth tokens (which stay encrypted on the Worker).
struct WhoopRelayAccess: Codable, Equatable {
    let host: String
    let key: String

    static let enabledKey = "whoop.relay.enabled"
    static let keychainService = "marke.whoop.relay"
    static let keychainAccount = "owner"

    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    init?(_ address: String, _ secret: String) {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let key = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty,
              !address.contains(where: \.isWhitespace),
              let parts = URLComponents(string: address.contains("://") ? address : "https://" + address),
              parts.scheme == "https",
              let host = parts.host,
              host.range(of: #"^[a-z0-9-]+\.[a-z0-9-]+\.workers\.dev$"#, options: .regularExpression) != nil,
              parts.port == nil,
              parts.user == nil,
              parts.password == nil,
              parts.query == nil,
              parts.fragment == nil,
              ["", "/"].contains(parts.path),
              key.range(of: #"^[A-Za-z0-9_-]{43,128}$"#, options: .regularExpression) != nil
        else { return nil }
        self.host = host
        self.key = key
    }

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
    }

    func save(defaults: UserDefaults = .standard) throws {
        var item = Self.query
        let fields: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(self),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        item.merge(fields) { _, new in new }
        var result = SecItemAdd(item as CFDictionary, nil)
        if result == errSecDuplicateItem {
            result = SecItemUpdate(Self.query as CFDictionary, fields as CFDictionary)
        }
        guard result == errSecSuccess else { throw URLError(.cannotCreateFile) }
        defaults.set(true, forKey: Self.enabledKey)
    }

    static func read() throws -> Self {
        var item = query
        item[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data
        else { throw URLError(.userAuthenticationRequired) }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    static func clear(defaults: UserDefaults = .standard) throws {
        let result = SecItemDelete(query as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw URLError(.cannotRemoveFile) }
        defaults.removeObject(forKey: enabledKey)
    }
}

enum WhoopRelayError: LocalizedError, Equatable {
    case rateLimited(retryAt: Date, message: String)
    case reconnectRequired(String)
    case invalidRelayKey(String)
    case noData(String)
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case let .rateLimited(retryAt, message):
            let formattedTime = retryAt.formatted(date: .omitted, time: .shortened)
            let base = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if base.isEmpty {
                return "WHOOP rate limit reached. Try again after \(formattedTime)."
            }
            return "\(base) Try again after \(formattedTime)."
        case let .invalidRelayKey(message),
             let .noData(message),
             let .reconnectRequired(message),
             let .unavailable(message):
            return message
        }
    }

    var macAnswer: WhoopMacAnswer {
        switch self {
        case let .rateLimited(retryAt, message):
            return .rateLimited(retryAt: retryAt, message: message)
        case let .invalidRelayKey(message),
             let .reconnectRequired(message):
            return .relayAuthRequired(message)
        case let .noData(message),
             let .unavailable(message):
            return .relayUnavailable(message)
        }
    }
}

private final class NoRelayRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest _: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

actor WhoopRelayClient {
    static let shared = WhoopRelayClient()

    static let scoredCacheTTL: TimeInterval = 900
    static let unscoredRecoveryCacheTTL: TimeInterval = 120
    static let defaultRateLimitCooldown: TimeInterval = 60

    enum Route: String, CaseIterable {
        case connect
        case disconnect
        case status
        case recovery
        case workouts

        var httpMethod: String {
            switch self {
            case .connect,
                 .disconnect:
                return "POST"
            case .recovery,
                 .status,
                 .workouts:
                return "GET"
            }
        }

        var isCacheable: Bool {
            self == .recovery || self == .workouts
        }
    }

    private struct ErrorPayload: Decodable {
        let error: String?
        let message: String?
        let retryAfterSeconds: Double?
        let retryAt: Date?
    }

    private struct RecoveryStateProbe: Decodable {
        let scoreState: String?
    }

    private let session: URLSession
    private let accessProvider: @Sendable() throws -> WhoopRelayAccess
    private let nowProvider: @Sendable() -> Date
    private var cache: [Route: (expiry: Date, data: Data)] = [:]
    private var blocked: [Route: Date] = [:]
    private var generation = 0

    init(
        configuration: URLSessionConfiguration = .ephemeral,
        accessProvider: @escaping @Sendable() throws -> WhoopRelayAccess = { try WhoopRelayAccess.read() },
        nowProvider: @escaping @Sendable() -> Date = { Date() }
    ) {
        session = URLSession(configuration: configuration, delegate: NoRelayRedirects(), delegateQueue: nil)
        self.accessProvider = accessProvider
        self.nowProvider = nowProvider
    }

    func reset() {
        cache = [:]
        blocked = [:]
        generation += 1
    }

    func cachedBlockUntil(for route: Route) -> Date? {
        blocked[route]
    }

    func request(_ route: Route, bypassCache: Bool = false) async throws -> Data {
        let now = nowProvider()
        if !bypassCache, route.isCacheable, let entry = cache[route], entry.expiry > now {
            return entry.data
        }
        if !bypassCache || route.isCacheable {
            cache[route] = nil
        }

        if let until = blocked[route], until > now {
            throw WhoopRelayError.rateLimited(
                retryAt: until,
                message: "WHOOP sync is paused."
            )
        }
        blocked[route] = nil

        let currentGeneration = generation
        let access: WhoopRelayAccess
        do {
            access = try accessProvider()
        } catch {
            throw WhoopRelayError.unavailable("Private WHOOP relay is not configured on this phone.")
        }

        guard let url = URL(string: "https://\(access.host)/\(route.rawValue)") else {
            throw WhoopRelayError.unavailable("Invalid private WHOOP relay address.")
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 35)
        request.httpMethod = route.httpMethod
        request.setValue("Bearer " + access.key, forHTTPHeaderField: "Authorization")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WhoopRelayError.unavailable("Could not reach the private WHOOP relay.")
        }

        guard currentGeneration == generation else {
            throw CancellationError()
        }
        guard let http = response as? HTTPURLResponse, http.url == url else {
            throw WhoopRelayError.unavailable("Unexpected response from the private WHOOP relay.")
        }

        let responseNow = nowProvider()
        let parsedError = try? WhoopAPIV2.decoder().decode(ErrorPayload.self, from: data)

        if http.statusCode == 429 || http.statusCode == 503 {
            if let retryAt = Self.parseRetryAt(http: http, payload: parsedError, now: responseNow) {
                blocked[route] = retryAt
                let fallback = http.statusCode == 429
                    ? "WHOOP rate limit reached. Wait before retrying."
                    : "WHOOP is temporarily unavailable. Wait before retrying."
                throw WhoopRelayError.rateLimited(
                    retryAt: retryAt,
                    message: Self.sanitizedMessage(parsedError?.message, fallback: fallback)
                )
            } else if http.statusCode == 429 {
                let retryAt = responseNow.addingTimeInterval(Self.defaultRateLimitCooldown)
                blocked[route] = retryAt
                throw WhoopRelayError.rateLimited(
                    retryAt: retryAt,
                    message: Self.sanitizedMessage(
                        parsedError?.message,
                        fallback: "WHOOP rate limit reached. Wait before retrying."
                    )
                )
            }
        }

        switch http.statusCode {
        case 200:
            if route == .workouts {
                cache[route] = (responseNow.addingTimeInterval(Self.scoredCacheTTL), data)
            } else if route == .recovery {
                let probe = try? JSONDecoder().decode(RecoveryStateProbe.self, from: data)
                let ttl = probe?.scoreState == "SCORED" ? Self.scoredCacheTTL : Self.unscoredRecoveryCacheTTL
                cache[route] = (responseNow.addingTimeInterval(ttl), data)
            }
            return data
        case 401:
            throw WhoopRelayError.reconnectRequired(
                "WHOOP sign-in expired. Open Settings → WHOOP → Recovery and sleep and tap Sign in to WHOOP."
            )
        case 403:
            throw WhoopRelayError.invalidRelayKey(
                "Private relay key rejected. Check your relay key in Settings → WHOOP → Recovery and sleep."
            )
        case 404:
            throw WhoopRelayError.noData(
                "WHOOP has no recovery data for the last month yet."
            )
        case 503:
            throw WhoopRelayError.unavailable(
                Self.sanitizedMessage(
                    parsedError?.message,
                    fallback: "Private WHOOP relay is not configured yet."
                )
            )
        default:
            throw WhoopRelayError.unavailable("Private WHOOP relay is unavailable right now.")
        }
    }

    private static func parseRetryAt(http: HTTPURLResponse, payload: ErrorPayload?, now: Date) -> Date? {
        var candidates: [Date] = []

        if let rawHeader = http.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawHeader.isEmpty,
           let seconds = Double(rawHeader),
           seconds.isFinite,
           seconds > 0
        {
            candidates.append(now.addingTimeInterval(min(86400, seconds)))
        }

        if let seconds = payload?.retryAfterSeconds, seconds.isFinite, seconds > 0 {
            candidates.append(now.addingTimeInterval(min(86400, seconds)))
        }

        if let retryAt = payload?.retryAt, retryAt > now {
            let capped = min(retryAt, now.addingTimeInterval(86400))
            candidates.append(capped)
        }

        return candidates.max()
    }

    private static func sanitizedMessage(_ message: String?, fallback: String) -> String {
        guard let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return fallback
        }
        return trimmed
    }
}

struct WhoopRelaySettingsSection: View {
    @ObservedObject var service: WhoopService
    @ObservedObject private var feed = ReviewFeed.shared
    @Environment(\.openURL) private var openURL
    @AppStorage(WhoopRelayAccess.enabledKey) private var enabled = false
    @State private var host = ""
    @State private var secret = ""
    @State private var note = ""
    @State private var busy = false

    var body: some View {
        Section("Private WHOOP relay") {
            if enabled {
                Text(host).font(.caption)
                Button("Sign in to WHOOP") { perform(.connect) }
                Button("Disconnect relay", role: .destructive) { perform(.disconnect) }
                Button("Forget on this phone only") { perform(nil) }
            } else {
                TextField("Worker address (example.workers.dev)", text: $host)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                SecureField("Private relay key", text: $secret)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Connect WHOOP") { perform(.connect) }
            }
            if !note.isEmpty {
                Text(note).font(.footnote)
            }
            Text(
                "Use your own Cloudflare Worker. The relay key stays in this phone's Keychain. Forgetting locally leaves the cloud connection intact."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .listRowBackground(Color.chart)
        .disabled(busy || feed.busy)
        .onAppear {
            if enabled { host = (try? WhoopRelayAccess.read().host) ?? "" }
        }
    }

    private struct LinkResponse: Decodable { let url: URL }

    private func perform(_ route: WhoopRelayClient.Route?) {
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                if route == .connect {
                    if !enabled {
                        guard let access = WhoopRelayAccess(host, secret) else {
                            note = "Enter the full workers.dev address and the 43+ character private relay key."
                            return
                        }
                        try access.save()
                        host = access.host
                        secret = ""
                    }
                    await WhoopRelayClient.shared.reset()
                    feed.clearSnapshot()
                    service.resetRelayRecoveryState()
                    let data = try await WhoopRelayClient.shared.request(.connect)
                    let link = try JSONDecoder().decode(LinkResponse.self, from: data).url
                    guard link.scheme == "https",
                          link.host == "api.prod.whoop.com",
                          link.port == nil,
                          link.path == "/oauth/oauth2/auth"
                    else { throw URLError(.badURL) }
                    note = "After signing in, return here and tap Refresh WHOOP Recovery."
                    openURL(link)
                } else {
                    if route == .disconnect {
                        _ = try await WhoopRelayClient.shared.request(.disconnect)
                    }
                    try WhoopRelayAccess.clear()
                    await WhoopRelayClient.shared.reset()
                    feed.clearSnapshot()
                    service.resetRelayRecoveryState(clearRecovery: true)
                    note = route == nil ? "Forgot this phone's key." : "Removed the relay's WHOOP tokens."
                    host = ""
                    await service.readRecovery(force: true)
                }
            } catch {
                note = error.localizedDescription
            }
        }
    }
}
