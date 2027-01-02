import Combine
import CoreBluetooth
import CoreData
import Foundation
import MockKit
import Swinject
import UIKit
import UserNotifications

// MARK: - Insulin action

/// Runs a temp target of its own, so the user's presets and targets are never changed.
struct WhoopGymTarget {
    static let name = "WHOOP Gym"
    static let target: Decimal = 130
    static let minutes: Decimal = 240

    enum Failure: LocalizedError, Equatable {
        case otherTargetRunning(String)
        case locked
        case notRunning

        var errorDescription: String? {
            switch self {
            case let .otherTargetRunning(name): return "\"\(name)\" is already running, so it was left alone."
            case .locked: return "Simulator or upload settings changed. Gym did not start."
            case .notRunning: return "WHOOP Gym is not running."
            }
        }
    }

    struct Running: Equatable {
        let name: String
        let target: Decimal
        let start: Date
        let end: Date
        var isWhoopGym: Bool { name == WhoopGymTarget.name }
        /// An early target is the same guarded WHOOP Gym target, told apart by its shorter length,
        /// so saying the gym is coming needs no stored state of its own to survive a restart.
        var isEarlyGym: Bool {
            isWhoopGym && Int(end.timeIntervalSince(start) / 60) == Int(truncating: WhoopPreGym.minutes as NSNumber)
        }

        /// Whether this is the cut for that workout, and not a Gym target under the same name. Only
        /// a cut starts after its workout and ends `fadeHours` after it.
        func isCut(after workoutEnd: Date) -> Bool {
            isWhoopGym && !isEarlyGym && start >= workoutEnd
                && abs(end.timeIntervalSince(workoutEnd) - WhoopInsulinScale.fadeHours * 3600) < 300
        }
    }

    let resolver: Resolver
    var contextProvider: () -> NSManagedObjectContext = { CoreDataStack.shared.newTaskContext() }

    /// Why insulin may not change right now, or nil when it may.
    func lock() -> String? {
        guard let settings = resolver.resolve(SettingsManager.self)?.settings else {
            return "Insulin is unchanged. Trio is still starting."
        }
        return Self.lock(
            hasSimulatedPump: resolver.resolve(DeviceDataManager.self)?.pumpManager is MockPumpManager,
            uploadsToNightscout: settings.isUploadEnabled
        )
    }

    /// Another Trio on the same Nightscout can import temp targets and run them on a real pump.
    static func lock(hasSimulatedPump: Bool, uploadsToNightscout: Bool) -> String? {
        WhoopGymLock.reason(hasSimulatedPump: hasSimulatedPump, uploadsToNightscout: uploadsToNightscout)
    }

    /// True once a real pump is connected. A pump that has not loaded yet does not count.
    func hasRealPump() -> Bool {
        guard let pump = resolver.resolve(DeviceDataManager.self)?.pumpManager else { return false }
        return !(pump is MockPumpManager)
    }

    /// Why a determination must not be enacted while our target is running. See `WhoopGymLock`.
    static func enactmentBlockReason(
        gymRunning: Bool,
        hasSimulatedPump: Bool,
        uploadsToNightscout: Bool
    ) -> String? {
        WhoopGymLock.enactmentBlockReason(
            gymRunning: gymRunning,
            hasSimulatedPump: hasSimulatedPump,
            uploadsToNightscout: uploadsToNightscout
        )
    }

    /// Reads Core Data, because Trio writes its temp target file a moment after a change.
    func running() async throws -> Running? {
        let context = contextProvider()
        return try await context.perform {
            try context.fetch(TempTargetStored.fetch(.lastActiveTempTarget, ascending: false)).lazy
                .compactMap { row -> Running? in
                    guard let start = row.date, let minutes = row.duration?.doubleValue else { return nil }
                    let end = start.addingTimeInterval(minutes * 60)
                    guard start <= Date(), end > Date() else { return nil }
                    return Running(
                        name: row.name ?? "Temp target",
                        target: row.target?.decimalValue ?? 0,
                        start: start,
                        end: end
                    )
                }.first
        }
    }

    /// `old` is our own target to replace. Starting the new one ends it in the same transaction, so
    /// there is no moment without a cut, and a start that fails leaves it running.
    func start(
        minutes: Decimal = Self.minutes,
        target: Decimal = Self.target,
        replacing old: Running? = nil,
        authorized: () -> Bool
    ) async throws {
        if let other = try await running(), other != old { throw Failure.otherTargetRunning(other.name) }
        guard authorized() else { throw Failure.locked }
        let row = try await resolver.resolve(TempTargetsStorage.self)!.storeTempTarget(tempTarget: TempTarget(
            name: Self.name,
            createdAt: Date(),
            targetTop: target,
            targetBottom: target,
            duration: minutes,
            enteredBy: TempTarget.local,
            reason: TempTarget.custom,
            isPreset: false,
            enabled: false,
            halfBasalTarget: nil
        ))
        guard authorized() else {
            await removeUnactivatedRow(row)
            throw Failure.locked
        }
        try await resolver.resolve(AdjustmentManager.self)!.activateTempTarget(.objectID(row), source: .app)
        try await keepOffNightscout()
    }

    private func removeUnactivatedRow(_ objectID: NSManagedObjectID) async {
        let context = contextProvider()
        await context.perform {
            guard let stored = try? context.existingObject(with: objectID) else { return }
            context.delete(stored)
            if context.hasChanges { try? context.save() }
        }
    }

    func cancel() async throws {
        guard try await running()?.isWhoopGym == true else { throw Failure.notRunning }
        try await resolver.resolve(AdjustmentManager.self)!.cancelTempTarget(source: .app)
        try await keepOffNightscout()
    }

    /// Marks our entries as already sent, so turning upload on later does not send them.
    func keepOffNightscout() async throws {
        let context = contextProvider()
        try await context.perform {
            let named = NSPredicate(format: "name == %@", Self.name)
            let rows = TempTargetStored.fetchRequest() as NSFetchRequest<TempTargetStored>
            rows.predicate = named
            try context.fetch(rows).forEach { $0.isUploadedToNS = true }
            let runs = TempTargetRunStored.fetchRequest() as NSFetchRequest<TempTargetRunStored>
            runs.predicate = named
            try context.fetch(runs).forEach { $0.isUploadedToNS = true }
            if context.hasChanges { try context.save() }
        }
    }
}

/// What Trio wanted to do at one moment.
struct WhoopInsulinSnapshot: Codable, Equatable {
    let date: Date
    let glucose: Double
    let target: Double
    let insulinRequested: Double
    let basalRate: Double?
    let smallBolus: Double

    init?(_ row: OrefDetermination) {
        guard let date = row.deliverAt, let target = row.currentTarget else { return nil }
        self.date = date
        self.target = target.doubleValue
        glucose = row.glucose?.doubleValue ?? 0
        insulinRequested = row.insulinReq?.doubleValue ?? 0
        basalRate = row.rate?.doubleValue
        smallBolus = row.smbToDeliver?.doubleValue ?? 0
    }
}

// MARK: - Service

/// Holds the WHOOP Bluetooth connection for the life of the app. Everything here runs on the main queue.
final class WhoopService: NSObject, ObservableObject {
    static let staleAfter: TimeInterval = WhoopConnectivity.staleAfter

    struct Device: Identifiable, Equatable {
        let id: UUID
        let name: String
    }

    @Published private(set) var profile = "No service detected"
    @Published private(set) var status = "No WHOOP connected."
    @Published private(set) var bluetoothAvailability: WhoopBluetoothAvailability = .starting
    @Published private(set) var strapConnection: WhoopStrapConnection = .notPaired
    @Published private(set) var heartRateUpdates: WhoopHeartRateUpdates = .notConnected
    @Published private(set) var heartRate: Int?
    /// Retained across disconnect and Bluetooth loss for diagnosis. Never displayed as live heart rate.
    @Published private(set) var lastValidReadingAt: Date?
    @Published private(set) var lastReconnectResult: WhoopReconnectResult?
    /// The strap's latest message when it could not be used. Nil when it is silent or readings are good.
    @Published private(set) var ignoredMessage: WhoopIgnoredMessage?
    @Published private(set) var isRetrying = false
    /// Advances on beats, staleness expiry, and app resume so Home and details share one freshness clock.
    @Published private(set) var freshnessTick = Date()
    @Published private(set) var hrv: Double?
    @Published private(set) var sendsBeatTiming = false
    @Published private(set) var loadToday = 0
    @Published private(set) var nearby: [Device] = []
    @Published private(set) var isScanning = false
    @Published private(set) var isDemo = false
    @Published private(set) var questionAsked: Date?
    @Published private(set) var lastAnswer: String?
    @Published private(set) var running: WhoopGymTarget.Running?
    @Published private(set) var before: WhoopInsulinSnapshot?
    @Published private(set) var after: WhoopInsulinSnapshot?
    @Published private(set) var note: String?
    @Published private(set) var isBusy = false
    @Published private(set) var isStale = true
    /// The insulin percentage in use right now, and the workout it follows.
    @Published private(set) var scale: WhoopInsulinScale?
    /// The window a target-route cut left for the learner. Never read by a dosing path.
    @Published private(set) var observations: [WhoopObservation] = []
    @Published private(set) var recovery: WhoopRecovery?
    /// What the Mac mini said the last time it was asked. Nil until then.
    @Published private(set) var macAnswer: WhoopMacAnswer?
    /// Typed in on the WHOOP screen, never built in: this repository is public.
    @Published private(set) var macAddress: String
    @Published private(set) var learner = WhoopLearner()
    @Published private(set) var sessionLedger = WhoopSessionLedger()
    @Published private(set) var diagnostics = WhoopDiagnosticsLog()
    @Published private(set) var deliveryAudit = WhoopDeliveryAuditLog()
    @Published var maxHeartRate: Int { didSet { defaults.set(maxHeartRate, forKey: Key.maxHeartRate) } }

    /// Single latest-reading timestamp shared across Home and WHOOP details.
    var lastBeat: Date? { lastValidReadingAt }
    var pairedName: String? { defaults.string(forKey: Key.deviceName) }
    /// Why WHOOP may not change insulin right now, Evan's master switch included.
    var insulinLock: String? {
        guard adjustmentsEnabled else { return "WHOOP is off, so insulin is unchanged." }
        return gym.lock()
    }

    /// Why the algorithm would ignore a cut right now, or nil when it would use one.
    /// Trio divides sensitivity by any percentage override, and the logarithmic dynamic
    /// ISF curve then multiplies by that sensitivity, so a cut would ask for more insulin
    /// rather than less. The app refuses to act there, and this says so before a workout
    /// rather than after one has been wasted.
    var algorithmLock: String? {
        guard let preferences = resolver.resolve(SettingsManager.self)?.preferences else { return nil }
        guard !WhoopInsulinScale.allowed(mock: true, uploading: false, preferences: preferences) else { return nil }
        // The percentage is refused here, but a temp target is not, so say which of those is true
        // rather than telling him the cut does nothing when it now would.
        switch WhoopCutRoute.route(cut: max(1, learner.cut), mock: true, uploading: false, preferences: preferences) {
        case .percentage,
             .target:
            return nil
        case let .blocked(reason):
            return "Insulin is unchanged because Dynamic ISF is set to its logarithmic curve, where a percentage cut would raise insulin instead of lowering it. A higher target would work instead, but \(reason.prefix(1).lowercased() + reason.dropFirst())"
        }
    }

    private enum Key {
        static let deviceID = "whoop.deviceID"
        static let deviceName = "whoop.deviceName"
        static let maxHeartRate = "whoop.maxHeartRate"
        static let load = "whoop.load"
        static let loadDay = "whoop.loadDay"
        static let answer = "whoop.answer"
        static let before = "whoop.before"
        static let lastValidReadingAt = "whoop.lastValidReadingAt"
        static let lastReconnectResult = "whoop.lastReconnectResult"
        static let silentSince = "whoop.silentSince"
        static let recovery = "whoop.recovery"
        static let takenBack = "whoop.takenBack"
        static let recoveryReadDay = "whoop.recoveryReadDay"
        static let macAddress = "whoop.macAddress"
    }

    /// How long to wait before looking again on a day that had nothing final yet.
    private static let recoveryRetryInterval: TimeInterval = 600

    private static let restoreIdentifier = "mark-e.whoop.central"
    private static let heartRateService = CBUUID(string: "180D")
    private static let services = [heartRateService, CBUUID(string: WhoopProfile.four), CBUUID(string: WhoopProfile.five)]
    private static let heartRateMeasurement = CBUUID(string: "2A37")

    private let resolver: Resolver
    private let gym: WhoopGymTarget
    private let defaults: UserDefaults
    private let contextProvider: () -> NSManagedObjectContext
    private let recoveryReader: WhoopRecoveryReader
    /// Guards against asking again on every refresh. The WHOOP screen refreshes every
    /// five seconds, and a morning with nothing synced yet has nothing to mark as done.
    private var lastRecoveryAttempt: Date?
    private var isReadingRecovery = false
    let log = WhoopLog()
    private var bpmsSinceLoop: [Int] = []
    private var answerSinceLoop: String?
    private var lastEffortBeat: Date?
    private var hasConnectedBefore = false
    private var freshnessTimer: Timer?
    private var session = WhoopSession() {
        didSet {
            guard !isDemo, oldValue != session else { return }
            if session.qualified {
                defaults.set(try? JSONEncoder().encode(session), forKey: "whoop.qualifiedSession")
            } else if oldValue.qualified {
                defaults.removeObject(forKey: "whoop.qualifiedSession")
            }
        }
    }

    private var effort = WhoopEffort()
    private var beatWindow = WhoopBeatWindow()
    private var outage = WhoopOutage()
    /// First connection with no reading ever received. Saved, so rejoins and relaunches do not repeat the alert.
    var silentSince: Date? { defaults.object(forKey: Key.silentSince) as? Date }
    private static let outageID = "mark-e.whoop.outage"
    private var monitoringStarted = false
    private var retryTimer: Timer?
    private var retryDelay: TimeInterval = 5
    private var manualRetryTimer: Timer?
    static let manualRetryLimit: TimeInterval = 20
    private var awaitingFirstSampleSince: Date?
    private var lastLinkReset: Date?
    private var central: CBCentralManager?
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var connected: CBPeripheral?
    private var demoTimer: Timer?
    private var subscriptions = Set<AnyCancellable>()

    init(
        resolver: Resolver,
        defaults: UserDefaults = .standard,
        gym: WhoopGymTarget? = nil,
        recoveryReader: WhoopRecoveryReader = WhoopRecoveryReader(),
        contextProvider: @escaping () -> NSManagedObjectContext = { CoreDataStack.shared.newTaskContext() }
    ) {
        self.contextProvider = contextProvider
        self.resolver = resolver
        self.defaults = defaults
        self.recoveryReader = recoveryReader
        macAddress = defaults.string(forKey: Key.macAddress) ?? ""
        self.gym = gym ?? WhoopGymTarget(resolver: resolver)
        maxHeartRate = defaults.integer(forKey: Key.maxHeartRate)
        super.init()
        defaults.removeObject(forKey: WhoopInsulinScale.confirmedKey)
        if let data = defaults.data(forKey: "whoop.qualifiedSession"),
           let restored = try? JSONDecoder().decode(WhoopSession.self, from: data) { session = restored }
        lastAnswer = defaults.string(forKey: Key.answer)
        before = defaults.data(forKey: Key.before).flatMap { try? JSONDecoder().decode(WhoopInsulinSnapshot.self, from: $0) }
        learner = defaults.data(forKey: WhoopLearner.key)
            .flatMap { try? JSONDecoder().decode(WhoopLearner.self, from: $0) } ?? WhoopLearner()
        sessionLedger = defaults.data(forKey: WhoopSessionLedger.defaultsKey)
            .flatMap { try? JSONDecoder().decode(WhoopSessionLedger.self, from: $0) } ?? WhoopSessionLedger()
        deliveryAudit = defaults.data(forKey: WhoopDeliveryAuditLog.defaultsKey)
            .flatMap { try? JSONDecoder().decode(WhoopDeliveryAuditLog.self, from: $0) } ?? WhoopDeliveryAuditLog()
        scale = defaults.data(forKey: WhoopInsulinScale.key)
            .flatMap { try? JSONDecoder().decode(WhoopInsulinScale.self, from: $0) }
        observations = defaults.data(forKey: WhoopObservation.key)
            .flatMap { try? JSONDecoder().decode([WhoopObservation].self, from: $0) } ?? []
        recovery = defaults.data(forKey: Key.recovery)
            .flatMap { try? JSONDecoder().decode(WhoopRecovery.self, from: $0) }
        loadToday = defaults.string(forKey: Key.loadDay) == Self.day() ? defaults.integer(forKey: Key.load) : 0
        lastValidReadingAt = defaults.object(forKey: Key.lastValidReadingAt) as? Date
        lastReconnectResult = defaults.data(forKey: Key.lastReconnectResult)
            .flatMap { try? JSONDecoder().decode(WhoopReconnectResult.self, from: $0) }
        if CBManager.authorization == .denied || CBManager.authorization == .restricted {
            bluetoothAvailability = .unauthorized
        }
        strapConnection = savedDeviceID == nil ? .notPaired : .reconnecting
        if let name = pairedName {
            status = "Waiting for \(name)."
        }
        syncFreshness()
    }

    // MARK: - Overnight recovery

    /// Why last night's recovery is not being used, or nil when it is fresh and usable.
    var recoveryNote: String? {
        WhoopRecovery.staleReason(for: recovery, now: Date())
    }

    /// Why WHOOP's own numbers are not on screen or could not be asked for again, or nil when all is well.
    var macNote: String? {
        let now = Date()
        if recovery?.source == .whoop, recovery?.isFresh(now: now) == true {
            // The score stays, but a failed or rate-limited refresh must not look like it just succeeded.
            switch macAnswer {
            case .failed,
                 .rateLimited,
                 .relayAuthRequired,
                 .relayUnavailable,
                 .unreachable:
                break
            case .night,
                 .none,
                 .notSetUp:
                return nil
            }
        }
        return macAnswer?.note(now: now)
    }

    /// Clears recovery throttle/state after connecting, disconnecting, or forgetting the private WHOOP relay.
    @MainActor func resetRelayRecoveryState(clearRecovery: Bool = false) {
        lastRecoveryAttempt = nil
        macAnswer = nil
        defaults.removeObject(forKey: Key.recoveryReadDay)
        if clearRecovery, recovery?.source == .whoop {
            recovery = nil
            defaults.removeObject(forKey: Key.recovery)
        }
    }

    /// Saves where the Mac mini is. Blank clears it. False, and nothing saved, unless it is https.
    func setMacAddress(_ typed: String) -> Bool {
        let typed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard typed.isEmpty || WhoopMacAnswer.url(from: typed) != nil else { return false }
        macAddress = typed
        defaults.set(typed, forKey: Key.macAddress)
        // Today may already be marked done without the Mac. A new address is worth asking again for.
        defaults.removeObject(forKey: Key.recoveryReadDay)
        return true
    }

    /// Asks Apple Health for read access to the recovery signals, then reads straight away.
    @MainActor func requestRecoveryAccess() async {
        try? await recoveryReader.requestPermission()
        await readRecovery(at: Date(), force: true)
    }

    /// Reads last night's recovery from the Mac, or from Apple Health when the Mac has none.
    ///
    /// `force` is for the buttons. The daily path stops once a day's answer is final, and until
    /// then waits ten minutes between looks, so the WHOOP screen's five-second refresh cannot
    /// turn into a request every five seconds.
    @MainActor func readRecovery(at now: Date = Date(), force: Bool = false) async {
        let today = Self.day(now)
        guard force || defaults.string(forKey: Key.recoveryReadDay) != today else { return }
        guard !isReadingRecovery else { return }
        if !force, let last = lastRecoveryAttempt, now.timeIntervalSince(last) < Self.recoveryRetryInterval {
            return
        }
        lastRecoveryAttempt = now
        isReadingRecovery = true
        defer { isReadingRecovery = false }
        let answer = await recoveryReader.askMac(WhoopMacAnswer.url(from: macAddress), force: force)
        macAnswer = answer
        var found = answer.reading(now: now)
        if found == nil {
            // WHOOP's own reading of this night, once in hand, beats the backup.
            if recovery?.source == .whoop, recovery?.isFresh(now: now) == true { return }
            found = await recoveryReader.readLastNight(now: now, calendar: .current)
        }
        // Nothing yet is never marked as done, however late it is: some nights end after noon.
        guard let reading = found else { return }
        recovery = reading
        if answer.isFinal(now: now) { defaults.set(today, forKey: Key.recoveryReadDay) }
        if let data = try? JSONEncoder().encode(reading) { defaults.set(data, forKey: Key.recovery) }
    }

    deinit {
        retryTimer?.invalidate()
        freshnessTimer?.invalidate()
        demoTimer?.invalidate()
    }

    /// Called once at launch, after Trio's own services exist.
    func start() {
        monitoringStarted = true
        outage = WhoopOutage(scheduledFor: defaults.object(forKey: Self.outageID) as? Date)
        resolver.resolve(APSManager.self)?.lastLoopDateSubject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.logLoop()
                self?.refresh()
            }
            .store(in: &subscriptions)
        Foundation.NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.handleAppResume() }
            .store(in: &subscriptions)
        Foundation.NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.handleAppResume() }
            .store(in: &subscriptions)
        if savedDeviceID != nil { startCentral() }
        refresh()
    }

    /// One freshness and connectivity evaluation shared by Home and WHOOP details.
    func connectivity(at now: Date = Date()) -> WhoopConnectivitySnapshot {
        WhoopConnectivity.evaluate(
            bluetooth: bluetoothAvailability,
            connection: strapConnection,
            heartRateUpdates: heartRateUpdates,
            heartRate: heartRate,
            lastValidReadingAt: lastValidReadingAt,
            isDemo: isDemo,
            now: now,
            staleAfter: Self.staleAfter
        )
    }

    func syncFreshness(at now: Date = Date()) {
        freshnessTick = now
        isStale = !connectivity(at: now).isFresh
        if isStale, beatWindow.hasTiming {
            beatWindow = WhoopBeatWindow()
            sendsBeatTiming = false
            hrv = nil
        }
        let monitoring = savedDeviceID != nil && !isDemo
        if monitoring, strapConnection == .connected, lastValidReadingAt == nil, silentSince == nil {
            defaults.set(now, forKey: Key.silentSince)
        }
        guard monitoringStarted else { return }
        let action = outage.update(
            monitoring: monitoring,
            lastSample: lastValidReadingAt ?? silentSince,
            fresh: !isStale,
            now: now
        )
        if let action {
            let center = UNUserNotificationCenter.current()
            defaults.set(outage.scheduledFor, forKey: Self.outageID)
            switch action {
            case .cancel:
                center.removePendingNotificationRequests(withIdentifiers: [Self.outageID])
                center.removeDeliveredNotifications(withIdentifiers: [Self.outageID])
                diagnostics.record(.outageAlertCancelled, detail: "Outage alert cancelled", at: now)
            case let .schedule(delay):
                let content = UNMutableNotificationContent()
                content.title = "WHOOP heart rate paused"
                content.body = "Check Bluetooth and Heart Rate Broadcast. Mark-e will keep trying."
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
                diagnostics.record(.outageAlertScheduled, detail: "Scheduled outage alert", elapsedSeconds: delay, at: now)
                center
                    .add(UNNotificationRequest(
                        identifier: Self.outageID,
                        content: content,
                        trigger: trigger
                    )) { [weak self] error in
                        guard error != nil else { return }
                        DispatchQueue.main.async {
                            guard let self, self.outage.scheduledFor != nil else { return }
                            self.defaults.removeObject(forKey: Self.outageID)
                            self.outage = WhoopOutage()
                            self.diagnostics.record(.outageAlertFailed, detail: "Could not schedule outage alert", at: Date())
                            self.recordReconnect("Could not schedule the WHOOP outage alert.")
                        }
                    }
            }
        }
        // Re-discover a silent service without starting a second connection or polling a healthy strap.
        guard monitoring, bluetoothAvailability == .poweredOn, !isScanning,
              connected?.state == .connected, isStale
        else {
            retryTimer?.invalidate()
            retryTimer = nil
            retryDelay = 5
            return
        }
        guard retryTimer == nil else { return }
        retryTimer = Timer.scheduledTimer(withTimeInterval: retryDelay, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.retryTimer = nil
            guard !self.isDemo, !self.isScanning, self.bluetoothAvailability == .poweredOn,
                  let device = self.connected, device.identifier == self.savedDeviceID,
                  device.state == .connected, !self.connectivity().isFresh else { return }
            if WhoopLinkReset.isDue(
                lastSample: self.lastValidReadingAt,
                connectedAt: self.awaitingFirstSampleSince,
                lastReset: self.lastLinkReset,
                now: Date()
            ) {
                self.recordReconnect("No heart rate for 5 minutes. Reconnecting automatically.")
                self.resetLink(device)
                return
            }
            let usedDelay = self.retryDelay
            self.retryDelay = min(120, self.retryDelay * 2)
            self.diagnostics.record(
                .discoveryRetry,
                detail: "Silent link service rediscovery",
                elapsedSeconds: usedDelay,
                at: Date()
            )
            device.discoverServices(Self.services)
            self.syncFreshness()
        }
    }

    private func scheduleFreshnessTimer(from readingDate: Date) {
        freshnessTimer?.invalidate()
        let remaining = max(1, Self.staleAfter - Date().timeIntervalSince(readingDate) + 0.5)
        freshnessTimer = Timer.scheduledTimer(withTimeInterval: remaining, repeats: false) { [weak self] _ in
            self?.syncFreshness()
        }
    }

    private func recordReconnect(_ message: String, at date: Date = Date()) {
        guard !isRetrying else { return } // one steady message until the retry has a result
        let result = WhoopReconnectResult(date: date, message: message)
        lastReconnectResult = result
        guard !isDemo else { return }
        defaults.set(try? JSONEncoder().encode(result), forKey: Key.lastReconnectResult)
    }

    private func logLoop() {
        defer {
            bpmsSinceLoop = []
            answerSinceLoop = nil
        }
        guard !isDemo, let line = WhoopLog.line(
            date: Date(), bpms: bpmsSinceLoop, load: loadToday, hrv: connectivity().isFresh ? hrv : nil, answer: answerSinceLoop
        ) else { return }
        do {
            try log.append(line)
        } catch {
            note = "Could not save the heart rate log: \(error.localizedDescription)"
        }
    }

    /// The percentage the algorithm is using now.
    var percentNow: Int { WhoopInsulinScale.current(defaults) }

    private func save(_ scale: WhoopInsulinScale?) {
        self.scale = scale
        defaults.set(scale.flatMap { try? JSONEncoder().encode($0) }, forKey: WhoopInsulinScale.key)
        if scale == nil { defaults.removeObject(forKey: WhoopInsulinScale.confirmedKey) }
    }

    private func save(_ observations: [WhoopObservation]) {
        self.observations = observations.sorted { $0.workoutEnd < $1.workoutEnd }
        defaults.set(try? JSONEncoder().encode(self.observations), forKey: WhoopObservation.key)
    }

    /// Queues a finished workout to be learned from. A second one soon after must not replace the first.
    private func observe(_ workoutEnd: Date) {
        save(observations.filter { $0.workoutEnd != workoutEnd } + [WhoopObservation(workoutEnd: workoutEnd)])
    }

    private var due: WhoopDue? {
        guard insulinLock == nil else { return nil }
        return WhoopDue.pick(scale: scale, observation: observations.first, now: Date())
    }

    /// Whether the loop acts on the pump at all. Nothing is enacted with automation off, and only an
    /// enacted loop records the insulin a window needs, so an open loop can never learn.
    /// Settings that cannot be read yet are not reported as open; that is Trio still starting.
    private var loopEnacts: Bool {
        resolver.resolve(SettingsManager.self)?.settings.dosingMode.automation != .off
    }

    /// Why a finished workout has not been learned from yet, or nil when none is waiting.
    var learningNote: String? {
        if let paused = WhoopLearner.pausedReason(loopEnacts: loopEnacts) { return paused }
        return due == nil ? nil : "Waiting for the rest of a workout's glucose before learning from it."
    }

    /// Tells the algorithm the cut is still allowed. Without this it falls back to 100 within 11 minutes.
    /// While Trio is still starting nothing is confirmed, and nothing is thrown away either.
    private func confirmSafety() {
        guard scale != nil else { return }
        guard resolver.resolve(SettingsManager.self)?.settings != nil,
              resolver.resolve(DeviceDataManager.self)?.pumpManager != nil
        else {
            defaults.removeObject(forKey: WhoopInsulinScale.confirmedKey)
            return
        }
        if let lock = insulinLock {
            save(nil as WhoopInsulinScale?)
            note = lock
        } else {
            defaults.set(Date(), forKey: WhoopInsulinScale.confirmedKey)
        }
    }

    private func save(_ learner: WhoopLearner) {
        self.learner = learner
        defaults.set(try? JSONEncoder().encode(learner), forKey: WhoopLearner.key)
    }

    private func save(_ ledger: WhoopSessionLedger) {
        sessionLedger = ledger
        guard !isDemo else { return }
        defaults.set(try? JSONEncoder().encode(ledger), forKey: WhoopSessionLedger.defaultsKey)
    }

    private func recordDelivery(_ receipt: WhoopDeliveryReceipt) {
        guard !isDemo else {
            deliveryAudit.append(receipt)
            return
        }
        WhoopDeliveryAuditLog.record(receipt, in: defaults)
        deliveryAudit = defaults.data(forKey: WhoopDeliveryAuditLog.defaultsKey)
            .flatMap { try? JSONDecoder().decode(WhoopDeliveryAuditLog.self, from: $0) } ?? WhoopDeliveryAuditLog()
    }

    /// Reconciles synced or imported WHOOP workouts into the durable W3 session ledger without altering dosing.
    func syncWorkouts(_ workouts: [WhoopWorkoutRecord]) {
        var copy = sessionLedger
        guard copy.sync(workouts: workouts) else { return }
        save(copy)
    }

    /// Corrects or dismisses a recorded session by its stable local ID.
    func correctSession(localID: UUID, label: WhoopActivityLabel, at date: Date = Date()) {
        var copy = sessionLedger
        copy.applyCorrection(localID: localID, label: label, at: date)
        save(copy)
        guard let end = copy.sessions.first(where: { $0.localID == localID })?.detectedEnd else { return }
        let isThisOne = { (other: Date) in abs(other.timeIntervalSince(end)) < 1 }
        let isWaiting = (observations.map(\.workoutEnd) + [scale?.workoutEnd].compactMap { $0 }).contains(where: isThisOne)
        if label == .dismissed {
            var learned = learner
            learned.forget(workoutEnding: end)
            let wasLearned = learned != learner
            if wasLearned { save(learned) }
            if wasLearned || isWaiting { takenBack = takenBack.filter { !isThisOne($0) } + [end] }
        } else if takenBack.contains(where: isThisOne) {
            // Dismissed by mistake, so learn from it after all. Only a workout that dismissing took
            // away comes back: one still going, or answered Neither, has no true end to score.
            // shortcut: the learner takes workouts in order, so one older than its newest lesson stays forgotten.
            takenBack.removeAll(where: isThisOne)
            if adjustmentsEnabled, !isWaiting { observe(end) }
        }
    }

    /// Ends of workouts that dismissing took away from the learner, so a mistaken tap can be undone.
    private var takenBack: [Date] {
        get { defaults.array(forKey: Key.takenBack) as? [Date] ?? [] }
        set { defaults.set(Array(newValue.suffix(20)), forKey: Key.takenBack) }
    }

    /// Resolves an ambiguous local session by binding it to a selected WHOOP workout ID.
    func bindSession(localID: UUID, to whoopID: String) {
        var copy = sessionLedger
        guard copy.bind(localID: localID, to: whoopID) else { return }
        save(copy)
    }

    /// Puts the last lesson back and restores the cut.
    func undo(_ lesson: WhoopLearner.Lesson) {
        var copy = learner
        copy.undo(lesson)
        save(copy)
    }

    /// Starts the cut after a workout. Called once heart rate has settled.
    private func workoutEnded(at end: Date, localID: UUID? = nil, startedAt: Date? = nil) {
        guard !isDemo else { return }
        let detectedLabel = pendingSessionLabel
        if let localID, let startedAt, end > startedAt {
            var copy = sessionLedger
            copy.recordDetection(localID: localID, start: startedAt, end: end, label: detectedLabel)
            pendingSessionLabel = nil
            save(copy)
        }
        // The master switch comes before every other check: off means no cut is even considered.
        // The session is still recorded above, so the ledger stays complete while WHOOP is off.
        guard adjustmentsEnabled else {
            note = "WHOOP is off, so this workout changed no insulin."
            return
        }
        // Say so, as the two neighbouring branches do. A workout that changed no insulin because
        // the pump or the upload setting moved used to leave no trace the user could see.
        if let insulinLock {
            note = insulinLock
            recordDelivery(WhoopDeliveryReceipt(action: "cut", stage: .blocked, detail: insulinLock))
            return
        }
        // What the session was, and whether it follows another, decides how much of the learned cut
        // applies. His own replay found isolated walks carried no extra risk, so they get none.
        let label = localID
            .flatMap { id in sessionLedger.sessions.first { $0.localID == id }?.resolvedLabel }
            ?? detectedLabel ?? .unknown
        let priorEnds = sessionLedger.sessions
            .filter { $0.localID != localID && !$0.isDismissed }
            .compactMap(\.effectiveEnd)
        let isRepeat = WhoopCutPolicy.isRepeatInCluster(endingAt: end, priorEnds: priorEnds)
        let cut = WhoopCutPolicy.cut(from: learner.cut, label: label, isRepeatInCluster: isRepeat)
        guard cut > 0 else {
            // A learned cut of zero zeroes every session type, so without this the guard would
            // fire on every future workout, nothing would ever be scored again and the cut could
            // never climb back. Recording the window costs no insulin and reopens that door.
            // A session whose own *kind* earns nothing is left alone: which kinds are worth
            // scoring is a modelling question this does not try to answer.
            if learner.cut == 0, WhoopCutPolicy.share(label: label, isRepeatInCluster: isRepeat) > 0 { observe(end) }
            return
        }
        let reason = WhoopCutPolicy.reason(label: label, isRepeatInCluster: isRepeat, cut: cut)
        // insulinLock passing above already established the simulated pump and uploads being off.
        switch WhoopCutRoute.route(
            cut: cut,
            mock: true,
            uploading: false,
            preferences: resolver.resolve(SettingsManager.self)?.preferences
        ) {
        case let .percentage(percent):
            // Only one cut runs at a time, but the workout it replaces is still worth learning from.
            if let scale { observe(scale.workoutEnd) }
            save(WhoopInsulinScale(percent: WhoopInsulinScale.highest - percent, workoutEnd: end, reason: reason))
        case let .target(target, delivers):
            observe(end)
            startCutTarget(target: target, delivers: delivers, reason: reason, workoutEnd: end)
        case let .blocked(why):
            // Nothing was delivered, but the workout is still worth learning from. Without this a
            // cut learned down to a few percent is too small to send as a target, so it would
            // teach nothing and stay there for good.
            observe(end)
            note = why
            recordDelivery(WhoopDeliveryReceipt(action: "cut", stage: .blocked, detail: why))
        }
    }

    /// Delivers the cut as a temp target, for the modes where a percentage would raise insulin.
    ///
    /// The window is recorded here, before delivery, rather than when the target is enacted. The
    /// record is what the learner scores, and losing it to a kill between routing and the async
    /// enactment is the exact silence this exists to end. It is also what the percentage route
    /// does, so a lesson arrives on the same terms either way. A workout whose target was refused
    /// at enactment is still worth scoring: the estimator asks how much of the insulin that
    /// actually acted was too much, which is a fair question whether or not a cut ran.
    ///
    /// shortcut: a temp target is one flat value, so this delivers the full cut until `fadeHours`
    /// after the workout and then stops, rather than the hold-then-fade shape the percentage route
    /// follows. It ends at the same moment and never cuts deeper than the learned amount, but it
    /// holds the cut longer than the approved curve does and returns to normal in one step.
    /// Upgrade when the Logarithmic route carries real evidence, by splitting it into a full-cut
    /// target for `holdHours` and a smaller one for the remainder; two targets on a dosing path
    /// need their own cancel-and-replace guards, which is why it is not done on a guess.
    private func startCutTarget(target: Decimal, delivers: Double, reason: String, workoutEnd: Date) {
        let mgdl = Double(truncating: target as NSNumber)
        // Counted from the workout, not from now: the app can notice an ended workout hours late,
        // and by then the percentage route would already be back to normal.
        var minutes = Int(workoutEnd.addingTimeInterval(WhoopInsulinScale.fadeHours * 3600).timeIntervalSinceNow / 60)
        // That exact length is how the early gym target is told apart, so a cut never uses it.
        if Decimal(minutes) == WhoopPreGym.minutes { minutes -= 1 }
        guard minutes > 0 else {
            let why = "This workout ended more than \(Int(WhoopInsulinScale.fadeHours)) hours ago, so it gets no cut."
            note = why
            recordDelivery(WhoopDeliveryReceipt(action: "cut_target", stage: .blocked, targetMGDL: mgdl, detail: why))
            return
        }
        let detail = "\(reason) Target \(target.formatted()) mg/dL, about \(Int(delivers.rounded()))% less insulin."
        recordDelivery(WhoopDeliveryReceipt(action: "cut_target", stage: .requested, targetMGDL: mgdl, detail: detail))
        Task { @MainActor in
            do {
                let running = try await self.gym.running()
                // A cut from an earlier workout gives way to this one, as it does on the percentage
                // route. Any other target was asked for, so it stays.
                let replaceable = running == nil || self.observations.contains {
                    $0.workoutEnd < workoutEnd && running?.isCut(after: $0.workoutEnd) == true
                }
                guard replaceable else {
                    self.note = "A temp target was already running, so the WHOOP cut was not applied."
                    self.recordDelivery(WhoopDeliveryReceipt(
                        action: "cut_target", stage: .blocked, targetMGDL: mgdl,
                        detail: "Another temp target was already running."
                    ))
                    return
                }
                try await self.gym.start(
                    minutes: Decimal(minutes),
                    target: target,
                    replacing: running
                ) { self.insulinLock == nil }
                self.recordDelivery(WhoopDeliveryReceipt(
                    action: "cut_target", stage: .enacted, targetMGDL: mgdl, detail: detail
                ))
            } catch {
                self.note = error.localizedDescription
                self.recordDelivery(WhoopDeliveryReceipt(
                    action: "cut_target", stage: .failed, targetMGDL: mgdl, detail: error.localizedDescription
                ))
            }
            self.refresh()
        }
    }

    private var pendingSessionLabel: WhoopActivityLabel?

    /// Once a cut has run its course, looks at what glucose did and moves the cut one step.
    ///
    /// Both delivery routes feed this. The percentage route is scored from its saved
    /// `WhoopInsulinScale`; the target route, which is the one logarithmic dynamic ISF takes,
    /// is scored from the `WhoopObservation` it leaves instead. Until that record existed this
    /// method returned at its first guard on every logarithmic workout and nothing was ever
    /// learned.
    @MainActor private func learnIfDue() async throws {
        guard let due else { return }
        let readings = try await glucose(from: due.workoutEnd, to: due.end)
        // No schedule means its file cannot be read yet, as just after a restart. Trio cannot loop either.
        guard let dosed = try await insulin(from: due.workoutEnd, to: due.end) else { return }
        // Re-read after the await: the record may have been consumed or cleared meanwhile.
        guard self.due == due else { return }
        // Dismissing a session means it was never a workout, so it teaches nothing.
        guard sessionLedger.sessions.detected(endingAt: due.workoutEnd)?.isDismissed != true else {
            return finish(due)
        }
        // Glucose can still be arriving when the window closes, so an incomplete one is kept for
        // a while rather than discarded on the spot, as it used to be. Missed loops never arrive,
        // so a window with a hole in those is dropped now and does not hold up a newer workout.
        let covered = WhoopWindow.values(readings, since: due.workoutEnd) != nil
        let looped = WhoopWindow.isCovered(byLoops: dosed.loops, from: due.workoutEnd, to: due.end)
        guard covered || !looped || !due.isWorthRetrying(at: Date()) else { return }
        finish(due)
        guard covered || !looped else {
            note = "Skipped learning because glucose coverage was incomplete."
            return
        }
        // Evan's insulin is Lyumjev, which peaks far earlier than Trio's 75-minute default, so the
        // estimate has to use his own peak or it credits every dose with less action than it had.
        let peak = resolver.resolve(SettingsManager.self)
            .map { Double(truncating: $0.preferences.insulinPeakTime as NSNumber) }
        guard looped,
              let needed = WhoopLearner.neededCut(
                  glucose: readings.map { (date: $0.0, value: $0.1) },
                  doses: dosed.doses,
                  sensitivity: dosed.sensitivity,
                  curve: peak.map { WhoopInsulinCurve(peak: $0) } ?? .standard
              )
        else {
            note = "Skipped learning because the insulin record for those hours was incomplete."
            return
        }
        var copy = learner
        copy.learn(
            from: due.workoutEnd,
            needed: needed,
            wentLow: readings.contains { $0.1 > 0 && $0.1 < WhoopLearner.floor }
        )
        save(copy)
    }

    /// Takes a workout off the waiting list, learned from or not.
    private func finish(_ due: WhoopDue) {
        switch due {
        case .percentage: save(nil as WhoopInsulinScale?)
        case let .target(observation): save(observations.filter { $0 != observation })
        }
    }

    /// The insulin Trio actually asked for in a window, and the sensitivity it used. Nil when the
    /// basal schedule cannot be read.
    ///
    /// Only insulin given inside the window counts, because that is all a cut running in the
    /// window could have taken away.
    private func insulin(from: Date, to: Date) async throws
        -> (doses: [(date: Date, units: Double)], sensitivity: Double, loops: [Date])?
    {
        guard let schedule = resolver.resolve(FileStorage.self)?
            .retrieve(OpenAPS.Settings.basalProfile, as: [BasalProfileEntry].self), !schedule.isEmpty
        else { return nil }
        let context = contextProvider()
        return try await context.perform {
            let request = OrefDetermination.fetchRequest() as NSFetchRequest<OrefDetermination>
            // Two hours early, the longest a temp basal runs, to see what was running at the start.
            request.predicate = NSPredicate(
                format: "timestamp >= %@ AND timestamp <= %@",
                from.addingTimeInterval(-2 * 3600) as NSDate, to as NSDate
            )
            request.sortDescriptors = [NSSortDescriptor(key: "timestamp", ascending: true)]
            let rows = try context.fetch(request)
            let orders = rows.compactMap { row in
                row.timestamp.map {
                    WhoopWindow.BasalOrder(date: $0, rate: row.rate?.doubleValue, minutes: row.duration?.doubleValue)
                }
            }
            var doses = WhoopWindow.basal(orders, from: from, to: to) { date in
                (try? Basal.basalLookup(schedule, now: date)).map { Double(truncating: $0 as NSNumber) } ?? 0
            }
            var sensitivities: [Double] = []
            for row in rows {
                guard let date = row.timestamp, date >= from else { continue }
                if let smb = row.smbToDeliver?.doubleValue, smb > 0 { doses.append((date: date, units: smb)) }
                if let isf = row.insulinSensitivity, isf.doubleValue > 0 { sensitivities.append(isf.doubleValue) }
            }
            let sensitivity = sensitivities.isEmpty ? 0 : sensitivities.reduce(0, +) / Double(sensitivities.count)
            // A suspended or empty pump refuses every order, and a loop it refused proves nothing was given.
            return (doses, sensitivity, rows.filter(\.enacted).compactMap(\.timestamp))
        }
    }

    /// Glucose Trio stored for this window. With Nightscout as the source, this is the user's real glucose.
    private func glucose(from: Date, to: Date) async throws -> [(Date, Double)] {
        let context = contextProvider()
        return try await context.perform {
            let request = GlucoseStored.fetchRequest() as NSFetchRequest<GlucoseStored>
            request.predicate = NSPredicate(format: "date >= %@ AND date <= %@", from as NSDate, to as NSDate)
            return try context.fetch(request).compactMap { row -> (Date, Double)? in
                guard let date = row.date else { return nil }
                return (date, Double(row.glucose))
            }
        }
    }

    static func isStale(lastBeat: Date?, now: Date = Date()) -> Bool {
        !WhoopConnectivity.isFresh(lastValidReadingAt: lastBeat, now: now, staleAfter: staleAfter)
    }

    /// No answer means the automatic start.
    static func mayStartGym(answer: WhoopAnswer?, stale: Bool, lock: String?) -> Bool {
        (answer ?? .cardio) == .cardio && !stale && lock == nil
    }

    /// Lifting or Neither undoes the automatic start, but never a Gym that was running before the question.
    static func undoesGym(answer: WhoopAnswer, asked: Date?, gymStart: Date) -> Bool {
        guard answer != .cardio, let asked else { return false }
        return gymStart >= asked
    }

    /// Runs after every Trio loop, on app resume, and each few seconds while the WHOOP screen is open.
    func refresh(at now: Date = Date()) {
        syncFreshness(at: now)
        let activeID = session.localID
        let activeStart = session.startedAt
        if let end = session.expire(at: now) {
            questionAsked = nil
            workoutEnded(at: end, localID: activeID, startedAt: activeStart)
        }
        confirmSafety()
        // On its own, because it can wait on the network and the checks below end insulin targets.
        Task { @MainActor in await readRecovery(at: now) }
        Task { @MainActor in
            do {
                try await learnIfDue()
                try await gym.keepOffNightscout()
                running = try await gym.running()
                guard let running, running.isWhoopGym else { return }
                after = try await determination(after: running.start)
                // An early target holds insulin back for a session that has not happened yet, so
                // stop waiting once it is clearly not coming. The target's own duration expires it
                // too, for the case where the app never wakes to run this.
                if running.isEarlyGym,
                   let reason = WhoopPreGym.expiry(
                       startedAt: running.start,
                       now: Date(),
                       workoutStarted: activeStart != nil
                   )
                {
                    try await gym.cancel()
                    self.running = nil
                    note = reason
                    recordDelivery(WhoopDeliveryReceipt(
                        action: "gym_cancel",
                        stage: .cancelled,
                        targetMGDL: Double(truncating: WhoopGymTarget.target as NSNumber),
                        detail: reason
                    ))
                    return
                }
                // Ask the whole lock, not just the pump: turning Nightscout upload on while the
                // target runs used to leave it running, where another Trio could import it.
                if let reason = insulinLock {
                    try await gym.cancel()
                    self.running = nil
                    note = reason + " WHOOP Gym was cancelled."
                    recordDelivery(WhoopDeliveryReceipt(
                        action: "gym_cancel",
                        stage: .blocked,
                        targetMGDL: Double(truncating: WhoopGymTarget.target as NSNumber),
                        detail: reason
                    ))
                }
            } catch {
                note = error.localizedDescription
            }
        }
    }

    // MARK: Answers

    func answer(_ answer: WhoopAnswer) {
        let asked = questionAsked
        questionAsked = nil
        lastAnswer = answer.rawValue
        answerSinceLoop = answer.rawValue
        pendingSessionLabel = WhoopActivityLabel(answer: answer)
        defaults.set(answer.rawValue, forKey: Key.answer)
        if !isDemo, let start = session.startedAt {
            var copy = sessionLedger
            let end = max(start.addingTimeInterval(60), lastEffortBeat ?? start.addingTimeInterval(60))
            copy.recordDetection(localID: session.localID, start: start, end: end)
            copy.applyCorrection(localID: session.localID, label: WhoopActivityLabel(answer: answer), at: Date())
            save(copy)
        }
        guard answer != .cardio else { return startGym(answer: answer) }
        if answer == .neither { session.reject() }
        change {
            guard let running = try await self.gym.running(), running.isWhoopGym,
                  Self.undoesGym(answer: answer, asked: asked, gymStart: running.start) else { return }
            try await self.gym.cancel()
        }
    }

    private func startGym(answer: WhoopAnswer?) {
        let stale = !connectivity(at: Date()).isFresh
        let lock = insulinLock
        guard Self.mayStartGym(answer: answer, stale: stale, lock: lock) else {
            let reason = stale ? "Heart rate is out of date. Insulin is unchanged." : (lock ?? "Locked")
            note = reason
            recordDelivery(WhoopDeliveryReceipt(action: "gym_start", stage: .blocked, targetMGDL: 130, detail: reason))
            return
        }
        change {
            guard try await self.gym.running()?.isWhoopGym != true else { return }
            let snapshot = try await self.determination(after: nil)
            self.recordDelivery(WhoopDeliveryReceipt(
                action: "gym_start",
                stage: .requested,
                targetMGDL: Double(truncating: WhoopGymTarget.target as NSNumber),
                rateUPerHr: snapshot?.basalRate,
                smbUnits: snapshot?.smallBolus,
                whoopScalePercent: self.percentNow,
                detail: "Requested WHOOP Gym target"
            ))
            do {
                try await self.gym.start {
                    self.insulinLock == nil && self.connectivity(at: Date()).isFresh
                }
                self.recordDelivery(WhoopDeliveryReceipt(
                    action: "gym_start",
                    stage: .enacted,
                    targetMGDL: Double(truncating: WhoopGymTarget.target as NSNumber),
                    whoopScalePercent: self.percentNow,
                    detail: "WHOOP Gym target activated in Core Data"
                ))
            } catch {
                self.recordDelivery(WhoopDeliveryReceipt(
                    action: "gym_start",
                    stage: .failed,
                    targetMGDL: Double(truncating: WhoopGymTarget.target as NSNumber),
                    detail: error.localizedDescription
                ))
                throw error
            }
            self.before = snapshot
            self.after = nil
            self.defaults.set(try? JSONEncoder().encode(snapshot), forKey: Key.before)
        }
    }

    /// Evan says a session is coming, so the target goes on before it starts. A cut that only
    /// reacts to a finished workout cannot take back insulin already delivered.
    ///
    /// Unlike the automatic start this does not require a fresh heart rate, because he is telling
    /// the app himself rather than the strap inferring it. It still obeys the insulin lock, and the
    /// target it sets is the ordinary WHOOP Gym target, so every other guard applies unchanged.
    func startEarlyGym() {
        let target = Double(truncating: WhoopGymTarget.target as NSNumber)
        if let lock = insulinLock {
            note = lock
            recordDelivery(WhoopDeliveryReceipt(action: "gym_start_early", stage: .blocked, targetMGDL: target, detail: lock))
            return
        }
        change {
            guard try await self.gym.running()?.isWhoopGym != true else {
                self.note = "A WHOOP Gym target is already running."
                return
            }
            self.recordDelivery(WhoopDeliveryReceipt(
                action: "gym_start_early",
                stage: .requested,
                targetMGDL: target,
                whoopScalePercent: self.percentNow,
                detail: "Requested an early WHOOP Gym target"
            ))
            do {
                try await self.gym.start(minutes: WhoopPreGym.minutes) { self.insulinLock == nil }
                self.recordDelivery(WhoopDeliveryReceipt(
                    action: "gym_start_early",
                    stage: .enacted,
                    targetMGDL: target,
                    whoopScalePercent: self.percentNow,
                    detail: "Early WHOOP Gym target set for \(Int(truncating: WhoopPreGym.minutes as NSNumber)) minutes"
                ))
            } catch {
                self.recordDelivery(WhoopDeliveryReceipt(
                    action: "gym_start_early",
                    stage: .failed,
                    targetMGDL: target,
                    detail: error.localizedDescription
                ))
                throw error
            }
        }
    }

    /// Evan's master switch. Off means WHOOP changes no insulin at all.
    ///
    /// Turning it off does not merely stop the next cut: it throws away the stored one, so the
    /// algorithm is back to normal insulin on its next loop, and cancels a WHOOP Gym target if
    /// one is running, because a target keeps shaping every dose while it lasts. The algorithm
    /// also reads the switch itself, in `WhoopInsulinScale.current`, so insulin returns to
    /// normal even if this cleanup fails or the app is killed midway.
    var adjustmentsEnabled: Bool {
        get { WhoopInsulinScale.adjustmentsEnabled(defaults) }
        set {
            guard newValue != adjustmentsEnabled else { return }
            objectWillChange.send()
            defaults.set(newValue, forKey: WhoopInsulinScale.enabledKey)
            recordDelivery(WhoopDeliveryReceipt(
                action: newValue ? "switch_on" : "switch_off",
                stage: newValue ? .requested : .cancelled,
                detail: newValue
                    ? "WHOOP was allowed to change insulin again."
                    : "WHOOP was switched off. Insulin is back to normal."
            ))
            guard !newValue else { return }
            save(nil as WhoopInsulinScale?)
            // The switch already discarded the percentage route's pending lesson; discard the
            // target route's too, so turning WHOOP off does not leave a window still to be scored.
            save([])
            note = "WHOOP is off. Insulin is back to normal."
            Task { @MainActor in
                if (try? await self.gym.running())?.isWhoopGym == true {
                    try? await self.gym.cancel()
                    self.recordDelivery(WhoopDeliveryReceipt(
                        action: "gym_cancel",
                        stage: .cancelled,
                        detail: "WHOOP Gym target cancelled because WHOOP was switched off."
                    ))
                }
                self.refresh()
            }
        }
    }

    func cancelGym() {
        session.reject()
        change {
            try await self.gym.cancel()
            self.recordDelivery(WhoopDeliveryReceipt(
                action: "gym_cancel",
                stage: .cancelled,
                detail: "WHOOP Gym target cancelled"
            ))
        }
    }

    private func change(_ action: @escaping @MainActor() async throws -> Void) {
        guard !isBusy else { return }
        isBusy = true
        note = nil
        Task { @MainActor in
            do {
                try await action()
            } catch {
                note = error.localizedDescription
            }
            isBusy = false
            refresh()
        }
    }

    /// The newest determination, or the first one that used the WHOOP Gym target since `start`.
    /// Trio's first recalculation after a change can still read the old target.
    private func determination(after start: Date?) async throws -> WhoopInsulinSnapshot? {
        let context = CoreDataStack.shared.newTaskContext()
        return try await context.perform {
            let request = OrefDetermination.fetchRequest() as NSFetchRequest<OrefDetermination>
            request.fetchLimit = 1
            request.sortDescriptors = [NSSortDescriptor(key: "deliverAt", ascending: start != nil)]
            if let start {
                request.predicate = NSPredicate(
                    format: "deliverAt >= %@ AND currentTarget == %@",
                    start as NSDate,
                    WhoopGymTarget.target as NSDecimalNumber
                )
            }
            return try context.fetch(request).first.flatMap(WhoopInsulinSnapshot.init)
        }
    }

    // MARK: Readings

    func handleReading(_ reading: HeartRateReading, at date: Date = Date()) {
        receive(reading, at: date)
    }

    func handleHeartRateMessage(_ data: Data, at date: Date = Date()) {
        guard let reading = HeartRateReading(data) else {
            let ignored = WhoopIgnoredMessage(data)
            if ignored != ignoredMessage { ignoredMessage = ignored }
            return
        }
        if ignoredMessage != nil { ignoredMessage = nil }
        receive(reading, at: date)
    }

    private func receive(_ reading: HeartRateReading, at date: Date = Date()) {
        let expiringID = session.localID
        let expiringStart = session.startedAt
        if let end = session.expire(at: date) { workoutEnded(at: end, localID: expiringID, startedAt: expiringStart) }
        if let lastEffortBeat, !(0 ... 60).contains(date.timeIntervalSince(lastEffortBeat)) {
            // Preserve a qualified session across a brief >60s hiccup so `expire(at:)` can finish it cleanly.
            clearReadings(disconnected: session.qualified, clearLastValidReading: false)
        }
        heartRate = reading.bpm
        bpmsSinceLoop.append(reading.bpm)
        lastEffortBeat = date
        lastValidReadingAt = date
        if !isDemo {
            defaults.set(date, forKey: Key.lastValidReadingAt)
            if let since = awaitingFirstSampleSince {
                awaitingFirstSampleSince = nil
                let latency = max(0, date.timeIntervalSince(since))
                diagnostics.record(
                    .firstFreshReading,
                    detail: "First fresh sample after connect",
                    elapsedSeconds: latency,
                    at: date
                )
            }
            diagnostics.noteBeatIntervals(!reading.beatSeconds.isEmpty, at: date)
        }
        if status != "Receiving heart rate.", !isDemo {
            status = "Receiving heart rate."
        }
        syncFreshness(at: date)
        if isRetrying { finishRetry(at: date) }
        scheduleFreshnessTimer(from: date)
        beatWindow.append(reading.beatSeconds, at: date)
        sendsBeatTiming = beatWindow.hasTiming
        hrv = beatWindow.milliseconds
        if effort.add(bpm: reading.bpm, at: date) {
            questionAsked = date
            startGym(answer: nil)
        }
        if let average = effort.finishedMinute {
            addLoad(average, at: date)
            guard !isDemo else { return }
            let sessionID = session.localID
            let sessionStart = session.startedAt
            let end = session.finishMinute(average, at: date)
            if session.isIdle { questionAsked = nil }
            if let end {
                questionAsked = nil
                workoutEnded(at: end, localID: sessionID, startedAt: sessionStart)
            }
        }
    }

    private func addLoad(_ average: Double, at date: Date) {
        let day = Self.day(date)
        if !isDemo, defaults.string(forKey: Key.loadDay) != day { loadToday = 0 }
        loadToday += WhoopScore.loadPerMinute(bpm: average, maxHeartRate: maxHeartRate)
        guard !isDemo else { return } // the demo's load is never saved
        defaults.set(day, forKey: Key.loadDay)
        defaults.set(loadToday, forKey: Key.load)
    }

    private static func day(_ date: Date = Date()) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }

    private func clearReadings(disconnected: Bool = false, clearLastValidReading: Bool = false) {
        freshnessTimer?.invalidate()
        freshnessTimer = nil
        ignoredMessage = nil
        heartRate = nil
        lastEffortBeat = nil
        if clearLastValidReading {
            lastValidReadingAt = nil
            defaults.removeObject(forKey: Key.lastValidReadingAt)
            defaults.removeObject(forKey: Key.silentSince)
        }
        hrv = nil
        sendsBeatTiming = false
        beatWindow = WhoopBeatWindow()
        bpmsSinceLoop = []
        effort = WhoopEffort()
        if !disconnected || !session.qualified { session = WhoopSession() }
        answerSinceLoop = nil
        questionAsked = nil
        loadToday = defaults.string(forKey: Key.loadDay) == Self.day() ? defaults.integer(forKey: Key.load) : 0
        syncFreshness()
    }

    // MARK: Demo

    #if targetEnvironment(simulator)
        /// Made-up beats, because the simulator has no Bluetooth. Starts 11 minutes into a workout.
        func startDemo() {
            demoTimer?.invalidate()
            forgetConnection()
            clearReadings(clearLastValidReading: true)
            isDemo = true
            strapConnection = .demo
            heartRateUpdates = .enabled
            status = "Demo heart rate. Not from a strap."
            let now = Date()
            for second in stride(from: -11 * 60, through: 0, by: 10) {
                receive(HeartRateReading(bpm: 150), at: now.addingTimeInterval(Double(second)))
            }
            demoTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                self?.receive(HeartRateReading(bpm: Int.random(in: 146 ... 154)))
            }
        }

        /// Stops sending beats, so the data goes stale while connected.
        func stopDemoBeats() {
            demoTimer?.invalidate()
            demoTimer = nil
            status = "Demo beats paused. Strap still shown as connected."
            syncFreshness()
        }
    #endif

    // MARK: Bluetooth

    private var savedDeviceID: UUID? { defaults.string(forKey: Key.deviceID).flatMap(UUID.init) }

    func scan() {
        demoTimer?.invalidate()
        if isDemo {
            isDemo = false
            clearReadings(clearLastValidReading: true)
            strapConnection = savedDeviceID == nil ? .notPaired : .reconnecting
            heartRateUpdates = .notConnected
        }
        nearby = []
        isScanning = true
        startCentral()
    }

    func stopScan() {
        guard isScanning else { return }
        isScanning = false
        if central?.state == .poweredOn { central?.stopScan() }
        if let name = pairedName {
            if connected?.state == .connected {
                strapConnection = .connected
                status = heartRate != nil ? "Receiving heart rate." : "Waiting for heart rate from \(name)."
            } else if central?.state == .poweredOn {
                connectSaved(retrying: hasConnectedBefore)
            } else {
                status = "Waiting for \(name)."
            }
        } else {
            strapConnection = .notPaired
            status = "No WHOOP connected."
        }
        syncFreshness()
    }

    func pair(_ device: Device) {
        stopScan()
        forgetConnection()
        clearReadings(clearLastValidReading: true)
        hasConnectedBefore = false
        lastReconnectResult = nil
        defaults.removeObject(forKey: Key.lastReconnectResult)
        defaults.set(device.id.uuidString, forKey: Key.deviceID)
        defaults.set(device.name, forKey: Key.deviceName)
        strapConnection = .connecting
        heartRateUpdates = .notConnected
        connectSaved(retrying: false)
    }

    func forget() {
        demoTimer?.invalidate()
        isDemo = false
        stopScan()
        forgetConnection()
        clearReadings(clearLastValidReading: true)
        hasConnectedBefore = false
        lastReconnectResult = nil
        defaults.removeObject(forKey: Key.lastReconnectResult)
        defaults.removeObject(forKey: Key.deviceID)
        defaults.removeObject(forKey: Key.deviceName)
        strapConnection = .notPaired
        heartRateUpdates = .notConnected
        status = "No WHOOP connected."
        syncFreshness()
    }

    func retryConnection() {
        guard !isDemo, !isRetrying, savedDeviceID != nil else { return }
        if central == nil {
            startCentral()
            return
        }
        guard bluetoothAvailability == .poweredOn else {
            syncFreshness()
            return
        }
        beginRetry()
        if let peripheral = connected, peripheral.state == .connected {
            resetLink(peripheral)
            return
        }
        connectSaved(retrying: true)
    }

    func beginRetry(at now: Date = Date()) {
        recordReconnect("Retrying the connection.", at: now)
        isRetrying = true
        manualRetryTimer?.invalidate()
        manualRetryTimer = Timer.scheduledTimer(withTimeInterval: Self.manualRetryLimit, repeats: false) { [weak self] _ in
            self?.finishRetry()
        }
    }

    func finishRetry(at now: Date = Date()) {
        guard isRetrying else { return }
        endRetry()
        let result: String
        if connectivity(at: now).isFresh {
            result = "Heart rate is back."
        } else if strapConnection != .connected {
            result = "The strap has not reconnected yet. Still trying."
        } else if heartRateUpdates != .enabled {
            result = "Reconnected, but heart rate updates are not on. \(heartRateUpdates.label)."
        } else if let ignoredMessage {
            result = "Reconnected, but the strap's heart rate was not usable. \(ignoredMessage.reason.rawValue)."
        } else {
            result = "Reconnected, but the strap is sending no heart rate."
        }
        recordReconnect(result, at: now)
    }

    private func endRetry() {
        manualRetryTimer?.invalidate()
        manualRetryTimer = nil
        isRetrying = false
    }

    /// A silent strap can still report 2A37 as notifying, so rediscovery changes nothing.
    /// Drop the link instead: didDisconnectPeripheral reconnects and subscribes again.
    private func resetLink(_ peripheral: CBPeripheral) {
        lastLinkReset = Date()
        strapConnection = .reconnecting
        heartRateUpdates = .notConnected
        status = "Reconnecting to \(pairedName ?? "WHOOP")."
        diagnostics.record(.discoveryRetry, detail: "Dropped silent link to reconnect", at: Date())
        syncFreshness()
        central?.cancelPeripheralConnection(peripheral)
    }

    func handleAppResume(at now: Date = Date()) {
        if let central {
            applyBluetoothAvailability(Self.availability(from: central.state), at: now)
            if central.state == .poweredOn, savedDeviceID != nil, !isDemo, !isScanning {
                if let peripheral = connected, peripheral.state == .connected {
                    strapConnection = .connected
                    if !heartRateUpdates.isEnabled {
                        heartRateUpdates = .enabling
                        peripheral.discoverServices(Self.services)
                    }
                } else if connected == nil || connected?.state == .disconnected {
                    connectSaved(retrying: true, reason: "App resumed. Reconnecting.")
                }
            }
        }
        refresh(at: now)
    }

    func applyBluetoothAvailability(_ availability: WhoopBluetoothAvailability, at now: Date = Date()) {
        let previous = bluetoothAvailability
        bluetoothAvailability = availability
        if previous != availability, !isDemo {
            diagnostics.record(.bluetoothState, detail: availability.label, at: now)
        }
        if availability != .poweredOn { endRetry() }
        switch availability {
        case .poweredOn:
            if previous == .poweredOff, savedDeviceID != nil, !isDemo {
                recordReconnect("Bluetooth turned back on. Reconnecting.", at: now)
            }
        case .unsupported:
            clearReadings(disconnected: true)
            strapConnection = savedDeviceID == nil ? .notPaired : .disconnected
            heartRateUpdates = .notConnected
            status = "This device has no Bluetooth."
            if previous != .unsupported { recordReconnect("Bluetooth unsupported on this device.", at: now) }
        case .unauthorized:
            clearReadings(disconnected: true)
            strapConnection = savedDeviceID == nil ? .notPaired : .disconnected
            heartRateUpdates = .notConnected
            status = "Allow Bluetooth for this app in iPhone Settings."
            if previous != .unauthorized { recordReconnect("Bluetooth permission denied.", at: now) }
        case .poweredOff:
            clearReadings(disconnected: true)
            strapConnection = savedDeviceID == nil ? .notPaired : .disconnected
            heartRateUpdates = .notConnected
            status = "Bluetooth is off."
            if previous != .poweredOff { recordReconnect("Bluetooth turned off.", at: now) }
        case .starting:
            clearReadings(disconnected: true)
            strapConnection = savedDeviceID == nil ? .notPaired : .reconnecting
            heartRateUpdates = .notConnected
            status = "Bluetooth is starting."
        }
        syncFreshness(at: now)
    }

    func handleConnected(at now: Date = Date()) {
        let wasReconnect = hasConnectedBefore
        hasConnectedBefore = true
        strapConnection = .connected
        heartRateUpdates = .enabling
        awaitingFirstSampleSince = now
        let name = pairedName ?? "WHOOP"
        status = "Waiting for heart rate from \(name)."
        if !isDemo {
            diagnostics.record(.connected, detail: wasReconnect ? "Reconnected" : "Connected", at: now)
        }
        recordReconnect(wasReconnect ? "Reconnected automatically to \(name)." : "Connected to \(name).", at: now)
        syncFreshness(at: now)
    }

    func handleDisconnected(errorDescription: String?, willRetry: Bool, at now: Date = Date()) {
        awaitingFirstSampleSince = nil
        clearReadings(disconnected: true)
        heartRateUpdates = .notConnected
        let name = pairedName ?? "WHOOP"
        strapConnection = savedDeviceID == nil ? .notPaired : (willRetry ? .reconnecting : .disconnected)
        let detail = errorDescription.map { " (\($0))" } ?? ""
        // A drop the Retry button asked for is not a link gap.
        if !isDemo, !isRetrying {
            diagnostics.record(.disconnected, detail: errorDescription ?? "Link lost", at: now)
        }
        if willRetry {
            status = "Reconnecting to \(name)."
            recordReconnect("Link lost\(detail). Retrying automatically.", at: now)
        } else {
            status = "Disconnected from \(name)."
            recordReconnect("Disconnected\(detail).", at: now)
        }
        syncFreshness(at: now)
    }

    func handleHeartRateUpdates(_ updates: WhoopHeartRateUpdates, at now: Date = Date()) {
        heartRateUpdates = updates
        let name = pairedName ?? "WHOOP"
        switch updates {
        case .enabled:
            status = heartRate != nil ? "Receiving heart rate." : "Waiting for heart rate from \(name)."
            recordReconnect("Heart rate updates enabled.", at: now)
        case .disabled:
            status = "Heart rate updates turned off on \(name)."
            recordReconnect("Heart rate updates disabled.", at: now)
        case .serviceMissing:
            status = "\(name) has no heart rate service. Enable Heart Rate Broadcast and reconnect."
            recordReconnect("Connected, but heart rate service missing.", at: now)
        case let .failed(reason):
            status = "Could not read heart rate: \(reason)"
            recordReconnect("Heart rate updates failed: \(reason).", at: now)
        case .enabling,
             .notConnected:
            break
        }
        syncFreshness(at: now)
    }

    private func forgetConnection() {
        endRetry()
        guard let old = connected else { return }
        profile = "No service detected"
        connected = nil
        central?.cancelPeripheralConnection(old)
    }

    private func startCentral() {
        if central == nil {
            central = CBCentralManager(
                delegate: self,
                queue: .main,
                options: [CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier]
            )
        } else {
            bluetoothReady()
        }
    }

    private static func availability(from state: CBManagerState) -> WhoopBluetoothAvailability {
        switch state {
        case .poweredOn: return .poweredOn
        case .poweredOff: return .poweredOff
        case .unauthorized: return .unauthorized
        case .unsupported: return .unsupported
        default: return .starting
        }
    }

    private func bluetoothReady() {
        guard let central, central.state == .poweredOn else { return }
        if isScanning {
            status = "Looking for heart rate devices."
            // A strap the WHOOP app already holds does not show up in a scan.
            central.retrieveConnectedPeripherals(withServices: Self.services).forEach { found($0, name: nil) }
            central.scanForPeripherals(withServices: Self.services)
        } else {
            connectSaved(retrying: hasConnectedBefore)
        }
    }

    private func connectSaved(retrying: Bool, reason: String? = nil) {
        guard let central, central.state == .poweredOn, let id = savedDeviceID else { return }
        guard let peripheral = peripherals[id] ?? central.retrievePeripherals(withIdentifiers: [id]).first else {
            strapConnection = .disconnected
            heartRateUpdates = .notConnected
            status = "Your iPhone no longer recognizes this WHOOP. Pair it again."
            recordReconnect("Saved WHOOP no longer recognized by iPhone.")
            syncFreshness()
            return
        }
        peripherals[id] = peripheral
        connected = peripheral
        peripheral.delegate = self
        if peripheral.state == .connected {
            strapConnection = .connected
            if !heartRateUpdates.isEnabled {
                heartRateUpdates = .enabling
                peripheral.discoverServices(Self.services)
            }
            syncFreshness()
            return
        }
        strapConnection = retrying ? .reconnecting : .connecting
        heartRateUpdates = .notConnected
        status = "Waiting for \(pairedName ?? "WHOOP"). Turn on Heart Rate Broadcast in the WHOOP app."
        if let reason { recordReconnect(reason) }
        syncFreshness()
        // Never times out, so iOS reconnects when the strap comes back, even in the background.
        if peripheral.state == .disconnected { central.connect(peripheral) }
    }

    private func found(_ peripheral: CBPeripheral, name: String?) {
        guard !nearby.contains(where: { $0.id == peripheral.identifier }) else { return }
        peripherals[peripheral.identifier] = peripheral
        nearby.append(Device(id: peripheral.identifier, name: name ?? peripheral.name ?? "Unnamed heart rate device"))
    }
}

extension WhoopService: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManager(_: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let id = savedDeviceID,
              let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?
              .first(where: { $0.identifier == id })
        else { return }
        peripherals[id] = restored
        connected = restored
        restored.delegate = self
        if restored.state == .connected {
            hasConnectedBefore = true
            strapConnection = .connected
            let hrChar = restored.services?
                .first(where: { $0.uuid == Self.heartRateService })?
                .characteristics?
                .first(where: { $0.uuid == Self.heartRateMeasurement })
            heartRateUpdates = hrChar?.isNotifying == true ? .enabled : .enabling
            diagnostics.record(.backgroundRestore, detail: "Restored connected peripheral", at: Date())
            recordReconnect("Restored connection in background.")
        } else {
            strapConnection = .reconnecting
            heartRateUpdates = .notConnected
            diagnostics.record(.backgroundRestore, detail: "Restored pending reconnect", at: Date())
            recordReconnect("Restored pending reconnect in background.")
        }
        syncFreshness()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let availability = Self.availability(from: central.state)
        applyBluetoothAvailability(availability)
        if availability == .poweredOn {
            bluetoothReady()
        }
    }

    func centralManager(
        _: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi _: NSNumber
    ) {
        found(peripheral, name: advertisementData[CBAdvertisementDataLocalNameKey] as? String)
    }

    func centralManager(_: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === connected else { return }
        handleConnected()
        peripheral.discoverServices(Self.services)
    }

    func centralManager(_: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral === connected else { return }
        handleDisconnected(errorDescription: error?.localizedDescription, willRetry: savedDeviceID != nil)
        connectSaved(retrying: true)
    }

    func centralManager(_: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral === connected else { return }
        handleDisconnected(errorDescription: error?.localizedDescription, willRetry: savedDeviceID != nil)
        connectSaved(retrying: true)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === connected else { return }
        if let error {
            handleHeartRateUpdates(.failed(error.localizedDescription))
            return
        }
        profile = WhoopProfile.label(peripheral.services?.map(\.uuid.uuidString) ?? [])
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.heartRateService }) else {
            handleHeartRateUpdates(.serviceMissing)
            return
        }
        peripheral.discoverCharacteristics([Self.heartRateMeasurement], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === connected else { return }
        if let error {
            handleHeartRateUpdates(.failed(error.localizedDescription))
            return
        }
        let matching = service.characteristics?.filter { $0.uuid == Self.heartRateMeasurement } ?? []
        guard !matching.isEmpty else {
            handleHeartRateUpdates(.serviceMissing)
            return
        }
        let unsubscribed = matching.filter { !$0.isNotifying }
        guard !unsubscribed.isEmpty else {
            diagnostics.record(
                .duplicateSubscriptionPrevented,
                detail: "2A37 already notifying; skipped duplicate subscribe",
                at: Date()
            )
            if !heartRateUpdates.isEnabled {
                heartRateUpdates = .enabled
            }
            return
        }
        heartRateUpdates = .enabling
        unsubscribed.forEach { peripheral.setNotifyValue(true, for: $0) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === connected, characteristic.uuid == Self.heartRateMeasurement else { return }
        if let error {
            handleHeartRateUpdates(.failed(error.localizedDescription))
            return
        }
        handleHeartRateUpdates(characteristic.isNotifying ? .enabled : .disabled)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === connected, peripheral.state == .connected, peripheral.identifier == savedDeviceID,
              !isDemo, bluetoothAvailability == .poweredOn, error == nil,
              characteristic.service?.uuid == Self.heartRateService, characteristic.uuid == Self.heartRateMeasurement,
              let data = characteristic.value
        else { return }
        if !heartRateUpdates.isEnabled { heartRateUpdates = .enabled }
        handleHeartRateMessage(data)
    }
}
