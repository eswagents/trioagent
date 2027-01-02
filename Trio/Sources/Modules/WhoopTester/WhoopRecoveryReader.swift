import Foundation
import HealthKit

/// Reads last night's recovery signals: from Evan's Mac mini first, then from Apple Health,
/// which is where the WHOOP app writes some of them.
///
/// The app never talks to WHOOP's servers and holds no WHOOP sign-in. The Mac does both, over
/// Evan's private network. Apple Health carries no HRV and no Recovery score, so it is only
/// the backup.
///
/// Workouts are not read here even though WHOOP writes them. Feature 1 already sees workouts
/// live over Bluetooth, and WHOOP logs a workout to the cloud up to 20 minutes late, so a
/// HealthKit workout would arrive after the cut it was meant to trigger had been needed.
class WhoopRecoveryReader {
    private let store = HKHealthStore()
    private let relayClient: WhoopRelayClient
    private let relayEnabled: @Sendable() -> Bool

    init(
        relayClient: WhoopRelayClient = .shared,
        relayEnabled: @escaping @Sendable() -> Bool = { WhoopRelayAccess.enabled }
    ) {
        self.relayClient = relayClient
        self.relayEnabled = relayEnabled
    }

    /// What this asks to read. Read-only: nothing is written back to Health.
    private static var readTypes: Set<HKObjectType> {
        var types: Set<HKObjectType> = []
        for identifier in [
            HKQuantityTypeIdentifier.restingHeartRate,
            .respiratoryRate,
            .oxygenSaturation
        ] {
            if let type = HKObjectType.quantityType(forIdentifier: identifier) { types.insert(type) }
        }
        if let sleep = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) { types.insert(sleep) }
        return types
    }

    var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    /// Asks for read access. Apple deliberately refuses to say whether read access was granted,
    /// so a granted request still tells you nothing: the only way to find out is to read and
    /// see whether anything comes back.
    func requestPermission() async throws {
        guard isAvailable else { throw HKError.notAvailableOnCurrentDevice }
        try await store.requestAuthorization(toShare: [], read: Self.readTypes)
    }

    /// Asks the private WHOOP relay (when enabled) or the Mac mini for the latest night WHOOP knows about.
    /// When the relay is disabled, delegates to `askMac(_:)` so existing Mac mini behavior and test stubs keep working.
    func askMac(_ url: URL?, force: Bool) async -> WhoopMacAnswer {
        if relayEnabled() {
            do {
                let data = try await relayClient.request(.recovery, bypassCache: force)
                let night = try WhoopAPIV2.decoder().decode(WhoopMacRecovery.self, from: data)
                return .night(night)
            } catch let error as WhoopRelayError {
                return error.macAnswer
            } catch is CancellationError {
                return .relayUnavailable("WHOOP refresh was interrupted. Try again.")
            } catch {
                return .relayUnavailable("Private WHOOP relay returned an unreadable response.")
            }
        }
        return await askMac(url)
    }

    /// Asks the Mac for the latest night WHOOP knows about. A nil address means it was never set up.
    func askMac(_ url: URL?) async -> WhoopMacAnswer {
        guard let url else { return .notSetUp }
        // Longer than the Mac gives WHOOP (25 s), so a slow WHOOP is not reported as an unreachable Mac.
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        guard let (data, response) = try? await URLSession.shared.data(for: request) else { return .unreachable }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let night = try? WhoopAPIV2.decoder().decode(WhoopMacRecovery.self, from: data)
        else { return .failed }
        return .night(night)
    }

    /// Last night's reading, or nil when Health has nothing for it.
    ///
    /// Every value is run through `WhoopRecovery.checked`, so an implausible one is dropped
    /// rather than shown or believed.
    func readLastNight(now: Date = Date(), calendar: Calendar = .current) async -> WhoopRecovery? {
        guard isAvailable else { return nil }

        // Wide enough to hold last night even after a late sync. It can also hold the night
        // before, which is why `mainSleep` picks one night instead of adding everything up.
        // Without a sleep record there is no night to attach the numbers to. Better to report nothing.
        guard let night = await latestSleep(since: now.addingTimeInterval(-36 * 3600), until: now, calendar: calendar)
        else { return nil }

        // From the start of that sleep, so yesterday's numbers cannot pass for last night's.
        let since = night.start
        async let restingHeartRate = latestQuantity(
            .restingHeartRate,
            unit: .count().unitDivided(by: .minute()),
            since: since,
            until: now
        )
        async let respiratoryRate = latestQuantity(
            .respiratoryRate,
            unit: .count().unitDivided(by: .minute()),
            since: since,
            until: now
        )
        async let oxygenSaturation = latestQuantity(.oxygenSaturation, unit: .percent(), since: since, until: now)

        let reading = await WhoopRecovery(
            night: night.end,
            readAt: now,
            restingHeartRate: restingHeartRate,
            respiratoryRate: respiratoryRate,
            oxygenSaturation: oxygenSaturation,
            sleepHours: night.hours,
            source: .appleHealth
        ).checked

        return reading.hasAnyValue ? reading : nil
    }

    // MARK: - Queries

    private func latestQuantity(
        _ identifier: HKQuantityTypeIdentifier,
        unit: HKUnit,
        since: Date,
        until: Date
    ) async -> Double? {
        guard let type = HKObjectType.quantityType(forIdentifier: identifier) else { return nil }
        let samples = await self.samples(of: type, since: since, until: until)
        guard let sample = samples.first as? HKQuantitySample else { return nil }
        return sample.quantity.doubleValue(for: unit)
    }

    /// The main sleep of the window: when it ended, and how long was actually spent asleep.
    ///
    /// Time asleep, not time in bed. WHOOP writes one category sample per sleep stage, so the
    /// stages are summed; `inBed` is skipped so lying awake does not count as recovery.
    private func latestSleep(
        since: Date,
        until: Date,
        calendar: Calendar
    ) async -> (start: Date, end: Date, hours: Double)? {
        guard let type = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) else { return nil }
        let samples = await self.samples(of: type, since: since, until: until)

        let asleep = samples.compactMap { $0 as? HKCategorySample }.filter { sample in
            switch HKCategoryValueSleepAnalysis(rawValue: sample.value) {
            case .asleepCore,
                 .asleepDeep,
                 .asleepREM,
                 .asleepUnspecified:
                return true
            default:
                return false // .inBed and .awake are not sleep
            }
        }

        return WhoopRecovery.mainSleep(
            from: asleep.map { DateInterval(start: $0.startDate, end: $0.endDate) },
            now: until,
            calendar: calendar
        )
    }

    /// Newest-first samples of one type. Returns an empty array on any error, including the
    /// one Apple returns when read access was never granted.
    ///
    /// When WHOOP wrote any of them, only WHOOP's are returned, so an Apple Watch or another
    /// app cannot be mixed in. Otherwise all are returned.
    private func samples(of type: HKSampleType, since: Date, until: Date) async -> [HKSample] {
        let all: [HKSample] = await withCheckedContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(withStart: since, end: until, options: [])
            let newestFirst = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)
            let query = HKSampleQuery(
                sampleType: type,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [newestFirst]
            ) { _, samples, _ in
                continuation.resume(returning: samples ?? [])
            }
            store.execute(query)
        }
        let fromWhoop = all.filter {
            let source = $0.sourceRevision.source
            return (source.name + source.bundleIdentifier).localizedCaseInsensitiveContains("whoop")
        }
        return fromWhoop.isEmpty ? all : fromWhoop
    }
}
