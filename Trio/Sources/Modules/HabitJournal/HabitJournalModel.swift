import CoreData
import SwiftUI
import Swinject

/// Loads and saves the journal, and fills in what WHOOP and the glucose readings already know.
/// It reads only. Nothing here reaches insulin, targets or the WHOOP learner.
@MainActor final class HabitJournalModel: ObservableObject {
    static let shared = HabitJournalModel(
        store: .defaultStore,
        defaults: .standard,
        calendar: { Calendar.current },
        readings: HabitGlucose.since
    )

    static let longestName = 60
    private static let morningKey = "journal.morning"
    private static let lastShownKey = "journal.lastShown"

    @Published private(set) var archive = HabitArchive()
    /// What went wrong, in plain words.
    @Published private(set) var problem: String?
    @Published var openEachMorning: Bool {
        didSet { defaults.set(openEachMorning, forKey: Self.morningKey) }
    }

    /// Answers typed but not saved when an alarm closed the page. Kept until the app closes.
    var drafts: [String: [String: HabitAnswer]] = [:]

    private let store: HabitJournalStore
    private let defaults: UserDefaults
    private let calendar: () -> Calendar
    private let readings: (Date) async throws -> [(Date, Double)]
    private var loaded = false

    init(
        store: HabitJournalStore,
        defaults: UserDefaults,
        calendar: @escaping () -> Calendar,
        readings: @escaping (Date) async throws -> [(Date, Double)]
    ) {
        self.store = store
        self.defaults = defaults
        self.calendar = calendar
        self.readings = readings
        openEachMorning = defaults.object(forKey: Self.morningKey) as? Bool ?? true
        load()
    }

    func today(_ now: Date = Date()) -> HabitDay { .containing(now, calendar: calendar()) }

    func impacts(_ now: Date = Date()) -> [HabitImpact] { HabitImpact.all(archive, today: today(now)) }

    func habit(_ id: String) -> Habit? {
        (HabitLibrary.automatic + HabitLibrary.all + archive.custom).first { $0.id == id }
    }

    var activeHabits: [Habit] { archive.active.compactMap(habit) }

    /// The saved answers to the habits being asked about now.
    func typed(_ day: HabitDay) -> [String: HabitAnswer] {
        (archive.answers[day.key] ?? [:]).filter { archive.active.contains($0.key) }
    }

    /// What a page shows when it opens: answers an alarm interrupted, or the saved ones.
    func opening(_ day: HabitDay) -> [String: HabitAnswer] {
        (drafts[day.key] ?? typed(day)).filter { archive.active.contains($0.key) }
    }

    /// Brings answers saved elsewhere into an open page. Only what he changed on that page is kept over them.
    func merged(
        _ answers: [String: HabitAnswer],
        from old: [String: HabitAnswer],
        to new: [String: HabitAnswer]
    ) -> [String: HabitAnswer] {
        var result: [String: HabitAnswer] = [:]
        for id in archive.active { result[id] = answers[id] == old[id] ? new[id] : answers[id] }
        return result
    }

    func morningTitle(_ day: HabitDay, now: Date = Date()) -> String {
        let name = day.date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        let yesterday = HabitDay.calendarDate(now, calendar: calendar()).adding(-1)
        return day == yesterday ? "Yesterday, \(name)" : name
    }

    /// Whether he answered anything that day. WHOOP's own rows don't count.
    func answered(_ day: HabitDay) -> Bool {
        let automatic = HabitLibrary.automatic.map(\.id)
        return (archive.answers[day.key] ?? [:]).keys.contains { !automatic.contains($0) }
    }

    // MARK: Filling in

    func refresh(
        now: Date = Date(),
        sleep: WhoopRecovery?,
        workouts: [WorkoutReview.Session],
        workoutsReadAt: Date?,
        simulated: Bool
    ) async {
        if !loaded { load() }
        guard loaded else { return }
        let zone = calendar().timeZone
        let today = today(now)
        func zoneOf(_ day: HabitDay, _ archive: HabitArchive) -> TimeZone {
            archive.zones[day.key].flatMap(TimeZone.init(identifier:)) ?? zone
        }

        // The journal begins on the first day he opened it or answered for.
        let first = HabitDay(key: archive.zones.keys.min() ?? today.key)
        var days: [HabitDay] = []
        var day = max(first, today.adding(-HabitImpact.windowDays))
        while day <= today {
            days.append(day)
            day = day.adding(1)
        }
        // Late readings can still fill in a recent day. Older days are settled.
        let unsettled = days.filter { archive.summaries[$0.key] == nil || archive.canEdit($0, today: today) }

        // Read first, then change the archive in one go, so answers saved meanwhile are not lost.
        let glucose = try? await readings((unsettled.first ?? today).window(in: zone).start - 86400)

        var next = archive
        next.zones[today.key] = zone.identifier
        if simulated { next.simulatedDays.insert(today.key) }

        if let sleep, let hours = sleep.sleepHours {
            let woke = HabitDay.calendarDate(sleep.night, calendar: calendar())
            next.answers[woke.key, default: [:]][HabitLibrary.sleptShort] = HabitAnswer(yes: hours < 7)
        }

        for day in days {
            let window = day.window(in: zoneOf(day, next))
            if workouts.contains(where: { $0.start >= window.start && $0.start < window.end }) {
                next.answers[day.key, default: [:]][HabitLibrary.workedOut] = HabitAnswer(yes: true)
            } else if let workoutsReadAt, workoutsReadAt >= window.end {
                next.answers[day.key, default: [:]][HabitLibrary.workedOut] = HabitAnswer(yes: false)
            }
        }
        for day in unsettled where !next.simulatedDays.contains(day.key) {
            guard let glucose,
                  let summary = HabitDaySummary.make(day: day, zone: zoneOf(day, next), readings: glucose, now: now)
            else { continue }
            next.keep(summary, for: day)
        }
        if next != archive { commit(next) }
    }

    /// The same, with everything the app knows right now.
    func refresh(from resolver: Resolver) async {
        await refresh(
            sleep: resolver.resolve(WhoopService.self)?.recovery,
            workouts: ReviewFeed.shared.sessions,
            workoutsReadAt: ReviewFeed.shared.liveReadAt,
            simulated: resolver.resolve(SettingsManager.self)?.settings.cgm == .simulator
        )
    }

    // MARK: Saving

    /// Replaces the answers to the habits being asked about. WHOOP's rows and removed habits stay as they were.
    func save(_ answers: [String: HabitAnswer], for day: HabitDay, now: Date = Date()) -> Bool {
        guard archive.canEdit(day, today: today(now)) else {
            problem = "Only the last \(HabitArchive.editableDays) days can be changed."
            return false
        }
        var next = archive
        var saved = next.answers[day.key] ?? [:]
        for id in next.active { saved[id] = answers[id] }
        next.answers[day.key] = saved.isEmpty ? nil : saved
        if next.zones[day.key] == nil { next.zones[day.key] = calendar().timeZone.identifier }
        guard commit(next) else { return false }
        drafts[day.key] = nil
        return true
    }

    func setActive(_ ids: [String]) -> Bool {
        var next = archive
        next.active = ids
        return commit(next)
    }

    /// Returns the habit that already has this name instead of making a second one.
    func addCustom(name: String, detail: HabitDetail) -> Habit? {
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.longestName))
        guard !name.isEmpty else { return nil }
        let known = HabitLibrary.automatic + HabitLibrary.all + archive.custom
        if let same = known.first(where: { $0.name.lowercased() == name.lowercased() }) { return same }
        let habit = Habit(
            id: "mine." + UUID().uuidString, name: name, question: name + "?", category: "Yours", detail: detail
        )
        var next = archive
        next.custom.append(habit)
        return commit(next) ? habit : nil
    }

    // MARK: Opening by itself

    func morningDay(
        now: Date = Date(),
        glucose: (value: Double, date: Date)?,
        somethingOpen: Bool,
        alertShowing: Bool
    ) -> HabitDay? {
        guard loaded else { return nil }
        return HabitMorning.day(
            now: now,
            calendar: calendar(),
            archive: archive,
            lastShown: defaults.string(forKey: Self.lastShownKey),
            enabled: openEachMorning,
            glucose: glucose,
            somethingOpen: somethingOpen,
            alertShowing: alertShowing
        )
    }

    func markShown(_ day: HabitDay) { defaults.set(day.key, forKey: Self.lastShownKey) }

    // MARK: The file

    private func load() {
        do {
            archive = try store.load()
            loaded = true
            problem = nil
        } catch HabitJournalStore.Failure.newerVersion {
            problem = "This journal was saved by a newer mark-e. Update mark-e to open it."
        } catch {
            problem = "Your journal can't be read right now. Unlock your iPhone and try again."
        }
    }

    /// Nothing is ever saved over a journal that could not be read.
    @discardableResult private func commit(_ next: HabitArchive) -> Bool {
        guard loaded else { return false }
        do {
            try store.save(next)
        } catch {
            problem = "Your journal couldn't be saved. Try again."
            return false
        }
        archive = next
        problem = nil
        return true
    }
}

/// Glucose readings for the journal, read away from the main thread and never changed.
enum HabitGlucose {
    static func latest() async -> (value: Double, date: Date)? {
        let recent = try? await since(Date() - HabitMorning.oldestReading)
        return recent?.max { $0.0 < $1.0 }.map { ($0.1, $0.0) }
    }

    static func since(_ date: Date) async throws -> [(Date, Double)] {
        let context = CoreDataStack.shared.newTaskContext()
        return try await context.perform {
            let request: NSFetchRequest<GlucoseStored> = GlucoseStored.fetchRequest()
            request.predicate = NSPredicate(format: "date >= %@", date as NSDate)
            return try context.fetch(request).compactMap { row in row.date.map { ($0, Double(row.glucose)) } }
        }
    }
}
