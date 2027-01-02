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

    /// 6 AM on this date. A key that is not a date gives the distant past, which never holds readings.
    func start(in zone: TimeZone) -> Date {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return .distantPast }
        let wanted = DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: Self.startHour)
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
