import CoreData
import HealthKit
import SwiftUI

@MainActor final class ReviewFeed: ObservableObject {
    static let shared = ReviewFeed()
    typealias Session = WorkoutReview.Session
    @Published var sessions: [Session] = []
    @Published var status = "No source checked"
    @Published var checked: Date?
    /// When WHOOP itself last gave the whole list. Nil for a CSV or Apple Health, which can be missing workouts.
    @Published private(set) var liveReadAt: Date?
    @Published var cycleStrain: Double?
    @Published var cycleStart: Date?
    @Published var busy = false

    private var timer: Timer?
    private let health = HKHealthStore()
    private let relayClient: WhoopRelayClient
    private let relayEnabled: @Sendable() -> Bool

    init(
        relayClient: WhoopRelayClient = .shared,
        relayEnabled: @escaping @Sendable() -> Bool = { WhoopRelayAccess.enabled }
    ) {
        self.relayClient = relayClient
        self.relayEnabled = relayEnabled
    }

    func clearSnapshot() {
        sessions = []
        checked = nil
        liveReadAt = nil
        cycleStrain = nil
        cycleStart = nil
        status = "No source checked"
    }

    private struct Snapshot: Decodable {
        let fetched: Date
        let strain: Double?
        let cycleStart: Date?
        let records: [WhoopAPIV2.WorkoutPayload]
    }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { _ in
            Task { @MainActor in await ReviewFeed.shared.automatic() }
        }
        Task { await automatic() }
    }

    func automatic() async {
        if UserDefaults.standard.bool(forKey: "review.auto") { await refresh() }
    }

    func allowHealth() async {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        do {
            try await health.requestAuthorization(toShare: [], read: [HKObjectType.workoutType()])
            await refresh()
        } catch { status = "Health access unavailable" }
    }

    private func workouts(since: Date) async -> [Session] {
        guard HKHealthStore.isHealthDataAvailable() else { return [] }
        return await withCheckedContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(withStart: since, end: Date(), options: .strictStartDate)
            let query = HKSampleQuery(
                sampleType: HKObjectType.workoutType(),
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: nil
            ) { _, results, _ in
                let items = (results as? [HKWorkout] ?? []).compactMap { w -> Session? in
                    guard w.sourceRevision.source.bundleIdentifier.lowercased().contains("whoop") else { return nil }
                    let name: String
                    switch w.workoutActivityType {
                    case .functionalStrengthTraining,
                         .traditionalStrengthTraining: name = "Lifting"
                    case .hiking,
                         .walking: name = "Walk"
                    case .cycling,
                         .highIntensityIntervalTraining,
                         .rowing,
                         .running,
                         .swimming: name = "Cardio"
                    case .mixedCardio: name = "Mixed"
                    default: name = "Other"
                    }
                    return Session(id: "health-" + w.uuid.uuidString, start: w.startDate, end: w.endDate, name: name)
                }
                continuation.resume(returning: items)
            }
            health.execute(query)
        }
    }

    func refresh(force: Bool = false) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let since = Date() - 90 * 86400
        let defaults = UserDefaults.standard
        var reason = "Mac not configured"
        if relayEnabled() {
            reason = "Relay unavailable"
            do {
                let data = try await relayClient.request(.workouts, bypassCache: force)
                let result = try WhoopAPIV2.decoder().decode(Snapshot.self, from: data)
                guard abs(result.fetched.timeIntervalSinceNow) < 970 else { throw URLError(.badServerResponse) }
                show(result, since: since, source: "Private WHOOP relay")
                if let score = result.strain, (0 ... 21).contains(score), let start = result.cycleStart {
                    cycleStrain = score
                    cycleStart = start
                }
                return
            } catch let failure as WhoopRelayError {
                reason = failure.localizedDescription
            } catch { /* Keep the existing offline sources available. */ }
        } else if let address = defaults.string(forKey: "whoop.macAddress"),
                  let host = WhoopMacAnswer.url(from: address)?.host, host.hasSuffix(".ts.net"),
                  let url = URL(string: "https://\(host):9443/workouts")
        {
            reason = "Mac unavailable"
            do {
                let session = URLSession(configuration: .ephemeral)
                defer { session.finishTasksAndInvalidate() }
                let (data, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 25))
                let http = response as? HTTPURLResponse
                if http?.statusCode == 401 { reason = "Reconnect WHOOP on Mac" }
                if http?.statusCode == 403 { reason = "Mac access denied" }
                guard http?.statusCode == 200, response.url == url else { throw URLError(.badServerResponse) }
                let result = try WhoopAPIV2.decoder().decode(Snapshot.self, from: data)
                guard abs(result.fetched.timeIntervalSinceNow) <= 900 else { throw URLError(.badServerResponse) }
                show(result, since: since, source: "WHOOP API")
                return
            } catch { /* Fall through without mixing snapshots. */ }
        }
        if defaults.bool(forKey: "review.health") {
            let hk = await workouts(since: since)
            if !hk.isEmpty {
                replace(hk, since: since, source: "Apple Health · " + reason)
                return
            }
            reason += " · No WHOOP workouts readable in Health"
        }
        await localOnly(reason)
    }

    func preview(_ url: URL) async -> Bool {
        guard !busy else { return false }
        busy = true
        defer { busy = false }
        let items = await Task.detached { () -> [WhoopArchive.Workout] in
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            var archive = WhoopArchive()
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                try archive.load(handle.read(upToCount: WhoopArchive.maxBytes + 1) ?? Data())
                return archive.workouts
            } catch { return [] }
        }.value
        guard !items.isEmpty else { return false }
        showCSV(items, source: "CSV preview · memory only until refresh")
        return true
    }

    func localOnly(_ reason: String = "Sync off") async {
        let archive = await Task.detached { try? WhoopHistoryStore.defaultStore.load() }.value
        guard let archive, !archive.workouts.isEmpty else {
            status = reason + (checked == nil ? " · No CSV" : " · Showing previous snapshot")
            return
        }
        showCSV(archive.workouts, source: "CSV · " + reason)
    }

    private func showCSV(_ workouts: [WhoopArchive.Workout], source: String) {
        let csv = workouts.map {
            Session(
                id: "csv-\($0.start.timeIntervalSince1970)-\($0.end.timeIntervalSince1970)",
                start: $0.start,
                end: $0.end,
                name: $0.sport
            )
        }
        replace(csv, since: Date() - 90 * 86400, source: source)
    }

    private func show(_ result: Snapshot, since: Date, source: String) {
        let items = result.records.map {
            Session(
                id: "api-" + $0.id,
                start: $0.start,
                end: $0.end,
                name: $0.sportName ?? "Unknown",
                pending: $0.scoreState == "PENDING_SCORE"
            )
        }
        replace(items, since: since, source: source, date: result.fetched)
        liveReadAt = result.fetched
    }

    private func replace(_ items: [Session], since: Date, source: String, date: Date = Date()) {
        cycleStrain = nil
        cycleStart = nil
        var ids = Set<String>()
        sessions = items.filter { $0.start >= since && $0.end > $0.start && $0.end <= Date() && ids.insert($0.id).inserted }
            .sorted { $0.start > $1.start }
        checked = date
        liveReadAt = nil
        status = source
    }
}

enum ReviewHistory {
    static func load() async throws -> WorkoutReview.History {
        let context = CoreDataStack.shared.newTaskContext()
        return try await context.perform {
            let from = (Date() - 91 * 86400) as NSDate
            let glucose: NSFetchRequest<GlucoseStored> = GlucoseStored.fetchRequest()
            glucose.predicate = NSPredicate(format: "date >= %@", from)
            let meals: NSFetchRequest<CarbEntryStored> = CarbEntryStored.fetchRequest()
            meals.predicate = NSPredicate(format: "date >= %@ AND isFPU == NO", from)
            let pump: NSFetchRequest<PumpEventStored> = PumpEventStored.fetchRequest()
            pump.predicate = NSPredicate(
                format: "timestamp >= %@ AND type == %@",
                from,
                PumpEventStored.EventType.bolus.rawValue
            )
            return try WorkoutReview.History(
                glucose: context.fetch(glucose).compactMap { row in
                    row.date.map { ($0, Double(row.glucose)) }
                },
                meals: context.fetch(meals).compactMap(\.date),
                boluses: context.fetch(pump).compactMap {
                    guard !$0.isMutable, ($0.bolus?.amount?.doubleValue ?? 0) > 0 else { return nil }
                    return $0.timestamp
                }
            )
        }
    }
}
