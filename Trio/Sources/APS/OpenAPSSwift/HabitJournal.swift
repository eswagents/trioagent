import Foundation

// MARK: - Habit journal

/// A daily yes-or-no journal, compared with time in range. It only reads glucose.
/// Nothing that doses insulin may use anything in this file.

/// One journal day, 6 AM to 6 AM, so a late meal counts with the night after it.
struct HabitDay: Hashable, Comparable, Identifiable {
    static let startHour = 6

    /// The date the day began, such as "2027-01-01".
    let key: String
    var id: String { key }

    static func < (a: HabitDay, b: HabitDay) -> Bool { a.key < b.key }

    static func containing(_ date: Date, calendar: Calendar) -> HabitDay {
        let local = gregorian(calendar.timeZone)
        let day = HabitDay(date: date, in: local)
        return local.component(.hour, from: date) < startHour ? day.adding(-1) : day
    }

    /// The calendar date itself, with no 6 AM rule.
    static func calendarDate(_ date: Date, calendar: Calendar) -> HabitDay {
        HabitDay(date: date, in: gregorian(calendar.timeZone))
    }

    init(key: String) { self.key = key }

    private init(date: Date, in calendar: Calendar) {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        key = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    private static func gregorian(_ zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }

    /// 6 AM on this date, unless another hour is given. A key that is not a date gives the distant past,
    /// which never holds readings.
    func start(in zone: TimeZone, hour: Int = startHour) -> Date {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return .distantPast }
        let wanted = DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: hour)
        return Self.gregorian(zone).date(from: wanted) ?? .distantPast
    }

    func window(in zone: TimeZone) -> DateInterval {
        DateInterval(start: start(in: zone), end: max(start(in: zone), adding(1).start(in: zone)))
    }

    func adding(_ days: Int) -> HabitDay {
        let utc = Self.gregorian(TimeZone(secondsFromGMT: 0)!)
        let moved = utc.date(byAdding: .day, value: days, to: start(in: utc.timeZone)) ?? .distantPast
        return HabitDay(date: moved, in: utc)
    }
}

/// What a yes may also record. Impacts do not use it yet.
enum HabitDetail: String, Codable { case none, amount, time }

struct Habit: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    var question: String
    var category: String
    var detail: HabitDetail
    var unit: String?
}

struct HabitAnswer: Codable, Equatable {
    var yes: Bool
    var amount: Double?
    /// Minutes after midnight.
    var minutes: Int?
}

/// One finished day of glucose. Shares are percentages. Kept because Trio deletes readings after 90 days.
struct HabitDaySummary: Codable, Equatable {
    var readings: Int
    var coverage: Double
    var inRange: Double
    var below: Double
    var above: Double
    var average: Double
    var overnightInRange: Double?
}

struct HabitArchive: Codable, Equatable {
    static let currentVersion = 1
    static let editableDays = 14

    var version = Self.currentVersion
    /// The ids of the habits being asked about, in order.
    var active: [String] = []
    var custom: [Habit] = []
    /// By day, then by habit id. A missing answer is blank, never a no.
    var answers: [String: [String: HabitAnswer]] = [:]
    var summaries: [String: HabitDaySummary] = [:]
    /// The time zone each day was lived in.
    var zones: [String: String] = [:]
    /// Days with made-up glucose, which never count.
    var simulatedDays: Set<String> = []

    init() {}

    /// A missing field is empty, so a file from an earlier build still opens.
    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        version = try box.decodeIfPresent(Int.self, forKey: .version) ?? 1
        active = try box.decodeIfPresent([String].self, forKey: .active) ?? []
        custom = try box.decodeIfPresent([Habit].self, forKey: .custom) ?? []
        answers = try box.decodeIfPresent([String: [String: HabitAnswer]].self, forKey: .answers) ?? [:]
        summaries = try box.decodeIfPresent([String: HabitDaySummary].self, forKey: .summaries) ?? [:]
        zones = try box.decodeIfPresent([String: String].self, forKey: .zones) ?? [:]
        simulatedDays = try box.decodeIfPresent(Set<String>.self, forKey: .simulatedDays) ?? []
    }

    func canEdit(_ day: HabitDay, today: HabitDay) -> Bool {
        day <= today && day >= today.adding(-Self.editableDays)
    }
}

// MARK: - Glucose for one day

extension HabitDaySummary {
    static let slot: TimeInterval = 300
    static let neededCoverage = 0.7

    /// Nil until the day is over, or when too much of it has no reading.
    static func make(day: HabitDay, zone: TimeZone, readings: [(Date, Double)], now: Date) -> HabitDaySummary? {
        let window = day.window(in: zone)
        guard window.duration > 0, now >= window.end else { return nil }

        // Two apps uploading the same sensor give two readings in a slot. They count once.
        var slots: [Int: [Double]] = [:]
        for (date, value) in readings where value.isFinite && value > 0 && date >= window.start && date < window.end {
            slots[Int(date.timeIntervalSince(window.start) / slot), default: []].append(value)
        }
        let values = slots.mapValues { $0.reduce(0, +) / Double($0.count) }
        let coverage = Double(values.count) / (window.duration / slot)
        guard coverage >= neededCoverage else { return nil }

        func share(_ values: [Double], where test: (Double) -> Bool) -> Double {
            100 * Double(values.filter(test).count) / Double(values.count)
        }
        let all = Array(values.values)
        let midnight = day.adding(1).start(in: zone, hour: 0)
        let firstNightSlot = Int(midnight.timeIntervalSince(window.start) / slot)
        let night = values.filter { $0.key >= firstNightSlot }.map(\.value)
        let nightCovered = Double(night.count) >= neededCoverage * window.end.timeIntervalSince(midnight) / slot

        return HabitDaySummary(
            readings: all.count,
            coverage: coverage,
            inRange: share(all) { (70 ... 180).contains($0) },
            below: share(all) { $0 < 70 },
            above: share(all) { $0 > 180 },
            average: all.reduce(0, +) / Double(all.count),
            overnightInRange: nightCovered ? share(night) { (70 ... 180).contains($0) } : nil
        )
    }
}

extension HabitArchive {
    /// Trio deletes old readings, so a day read again later can hold less. The fuller one is kept.
    mutating func keep(_ summary: HabitDaySummary, for day: HabitDay) {
        if let saved = summaries[day.key], saved.readings > summary.readings { return }
        summaries[day.key] = summary
    }
}

// MARK: - Impacts

/// How time in range on a habit's yes days compares with its no days. A link, never a cause.
struct HabitImpact: Identifiable, Equatable {
    static let windowDays = 90
    static let daysToUnlock = 5
    static let daysToTrust = 15
    /// Gaps smaller than this many points are called negligible.
    static let smallestGap = 3.0
    /// How many standard errors a gap needs, which is about a 1 in 100 chance from luck alone.
    static let neededErrors = 2.6

    enum Level: Equatable {
        case locked(yesNeeded: Int, noNeeded: Int)
        case early
        case negligible
        case unclear
        case significant
    }

    struct Side: Equatable {
        let days: Int
        let inRange: Double
        let below: Double
        let above: Double
        let average: Double
        let overnight: Double?
    }

    let id: String
    let level: Level
    /// Yes days minus no days, in points of time in range. Nil while locked.
    let points: Double?
    let yes: Side?
    let no: Side?
    let yesDays: Int
    let noDays: Int

    /// Every habit asked about or answered in the window: most harmful first, then the closest to unlocking.
    static func all(_ archive: HabitArchive, today: HabitDay) -> [HabitImpact] {
        let first = today.adding(-windowDays)
        var yes: [String: [HabitDaySummary]] = [:]
        var no: [String: [HabitDaySummary]] = [:]
        var ids = Set(archive.active + HabitLibrary.automatic.map(\.id))
        for (key, answers) in archive.answers {
            let day = HabitDay(key: key)
            guard day >= first, day < today else { continue }
            ids.formUnion(answers.keys)
            guard !archive.simulatedDays.contains(key), let summary = archive.summaries[key] else { continue }
            for (id, answer) in answers {
                if answer.yes { yes[id, default: []].append(summary) } else { no[id, default: []].append(summary) }
            }
        }
        return ids.map { impact($0, yes: yes[$0] ?? [], no: no[$0] ?? []) }.sorted { a, b in
            switch (a.points, b.points) {
            case let (x?, y?): return x == y ? a.id < b.id : x < y
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a.daysMissing == b.daysMissing ? a.id < b.id : a.daysMissing < b.daysMissing
            }
        }
    }

    private var daysMissing: Int {
        if case let .locked(yesNeeded, noNeeded) = level { return yesNeeded + noNeeded }
        return 0
    }

    private static func impact(_ id: String, yes: [HabitDaySummary], no: [HabitDaySummary]) -> HabitImpact {
        let missing = (max(0, daysToUnlock - yes.count), max(0, daysToUnlock - no.count))
        guard missing == (0, 0) else {
            return HabitImpact(
                id: id, level: .locked(yesNeeded: missing.0, noNeeded: missing.1), points: nil,
                yes: nil, no: nil, yesDays: yes.count, noDays: no.count
            )
        }
        let points = mean(yes.map(\.inRange)) - mean(no.map(\.inRange))
        let error = (squaredError(yes.map(\.inRange)) + squaredError(no.map(\.inRange))).squareRoot()
        let level: Level
        if min(yes.count, no.count) < daysToTrust { level = .early }
        else if abs(points) < smallestGap { level = .negligible }
        else { level = abs(points) >= neededErrors * error ? .significant : .unclear }
        return HabitImpact(
            id: id, level: level, points: points, yes: side(yes), no: side(no),
            yesDays: yes.count, noDays: no.count
        )
    }

    private static func side(_ days: [HabitDaySummary]) -> Side {
        let nights = days.compactMap(\.overnightInRange)
        return Side(
            days: days.count,
            inRange: mean(days.map(\.inRange)),
            below: mean(days.map(\.below)),
            above: mean(days.map(\.above)),
            average: mean(days.map(\.average)),
            overnight: nights.isEmpty ? nil : mean(nights)
        )
    }

    private static func mean(_ values: [Double]) -> Double { values.reduce(0, +) / Double(values.count) }

    /// The sample variance divided by the number of days.
    private static func squaredError(_ values: [Double]) -> Double {
        let middle = mean(values)
        return values.reduce(0) { $0 + ($1 - middle) * ($1 - middle) } / Double(values.count - 1) / Double(values.count)
    }
}

// MARK: - Opening by itself

/// When the journal may open by itself: once each morning, and never in the way of his glucose.
enum HabitMorning {
    static let firstHour = 5
    static let lowestGlucose = 80.0
    static let oldestReading: TimeInterval = 15 * 60

    /// Yesterday, or nil to stay closed. `lastShown` is the key of the day it last opened for.
    static func day(
        now: Date,
        calendar: Calendar,
        archive: HabitArchive,
        lastShown: String?,
        enabled: Bool,
        glucose: (value: Double, date: Date)?,
        somethingOpen: Bool,
        alertShowing: Bool
    ) -> HabitDay? {
        guard enabled, !somethingOpen, !alertShowing else { return nil }
        guard let glucose, glucose.value >= lowestGlucose,
              now.timeIntervalSince(glucose.date) <= oldestReading else { return nil }
        let today = HabitDay.calendarDate(now, calendar: calendar)
        guard now >= today.start(in: calendar.timeZone, hour: firstHour) else { return nil }
        let yesterday = today.adding(-1)
        let automatic = HabitLibrary.automatic.map(\.id)
        guard lastShown != yesterday.key,
              !(archive.answers[yesterday.key] ?? [:]).keys.contains(where: { !automatic.contains($0) }) else { return nil }
        return yesterday
    }
}

// MARK: - Storage

/// The journal's one file. Locked with the phone and, unlike the WHOOP history, kept in backups:
/// these answers cannot be downloaded again.
struct HabitJournalStore {
    enum Failure: Error {
        /// The file is there but could not be read, for example while the phone is locked.
        case unreadable
        /// Written by a later mark-e.
        case newerVersion
    }

    static var defaultStore: HabitJournalStore {
        HabitJournalStore(fileURL: URL.applicationSupportDirectory.appendingPathComponent("mark-e-journal.json"))
    }

    let fileURL: URL

    func load() throws -> HabitArchive {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return HabitArchive() }
        guard let data = try? Data(contentsOf: fileURL) else { throw Failure.unreadable }

        struct Version: Decodable { let version: Int? }
        if let version = try? JSONDecoder().decode(Version.self, from: data).version, version > HabitArchive.currentVersion {
            throw Failure.newerVersion
        }
        if let archive = try? JSONDecoder().decode(HabitArchive.self, from: data) { return archive }

        // Read but not understood. Keep the bytes beside the new file instead of saving over them.
        let name = fileURL.deletingPathExtension().lastPathComponent
        let aside = fileURL.deletingLastPathComponent()
            .appendingPathComponent("\(name).corrupt-\(UUID().uuidString).json")
        do { try fm.moveItem(at: fileURL, to: aside) } catch { throw Failure.unreadable }
        return HabitArchive()
    }

    func save(_ archive: HabitArchive) throws {
        let data = try JSONEncoder().encode(archive)
        let folder = fileURL.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: temporary) }
        #if os(iOS)
            try data.write(to: temporary, options: [.atomic, .completeFileProtection])
        #else
            try data.write(to: temporary, options: [.atomic])
        #endif
        if fm.fileExists(atPath: fileURL.path) {
            _ = try fm.replaceItemAt(fileURL, withItemAt: temporary)
        } else {
            try fm.moveItem(at: temporary, to: fileURL)
        }
    }
}
