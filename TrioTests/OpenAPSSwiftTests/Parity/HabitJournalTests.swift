import Foundation
import Testing
@testable import Trio

@Suite("Habit journal") struct HabitJournalTests {
    let newYork = TimeZone(identifier: "America/New_York")!
    let losAngeles = TimeZone(identifier: "America/Los_Angeles")!

    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = newYork
        return calendar
    }

    func date(_ text: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = newYork
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text)!
    }

    func day(_ key: String) -> HabitDay { HabitDay(key: key) }

    // MARK: Days

    @Test func dayRunsSixToSix() {
        #expect(HabitDay.containing(date("2027-01-02 05:59"), calendar: calendar).key == "2027-01-01")
        #expect(HabitDay.containing(date("2027-01-02 06:00"), calendar: calendar).key == "2027-01-02")
    }

    /// The clocks move at 2 AM, between midnight and the 6 AM edge.
    @Test func dayEdgeHoldsOnClockChangeMornings() {
        #expect(HabitDay.containing(date("2027-03-14 05:59"), calendar: calendar).key == "2027-03-13")
        #expect(HabitDay.containing(date("2027-03-14 06:00"), calendar: calendar).key == "2027-03-14")
        #expect(HabitDay.containing(date("2027-11-07 05:59"), calendar: calendar).key == "2027-11-06")
        #expect(HabitDay.containing(date("2027-11-07 06:00"), calendar: calendar).key == "2027-11-07")
    }

    @Test func dayLengthFollowsClockChange() {
        #expect(day("2027-03-13").window(in: newYork).duration == 23 * 3600)
        #expect(day("2027-11-06").window(in: newYork).duration == 25 * 3600)
        #expect(day("2027-01-01").window(in: newYork).start == date("2027-01-01 06:00"))
    }

    @Test func travelKeepsSavedZone() {
        let east = day("2027-01-01").window(in: newYork).start
        let west = day("2027-01-01").window(in: losAngeles).start
        #expect(west.timeIntervalSince(east) == 3 * 3600)
    }

    @Test func addingDaysCrossesMonthsAndYears() {
        #expect(day("2027-01-01").adding(-1).key == "2026-12-31")
        #expect(day("2027-03-13").adding(1).key == "2027-03-14")
        #expect(day("2026-12-31") < day("2027-01-01"))
    }

    @Test func editsReachBackFourteenDays() {
        let archive = HabitArchive()
        let today = day("2027-01-20")
        #expect(archive.canEdit(today, today: today))
        #expect(archive.canEdit(today.adding(-14), today: today))
        #expect(!archive.canEdit(today.adding(-15), today: today))
        #expect(!archive.canEdit(today.adding(1), today: today))
    }

    // MARK: Storage

    func temporaryStore() throws -> HabitJournalStore {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return HabitJournalStore(fileURL: folder.appendingPathComponent("mark-e-journal.json"))
    }

    @Test func missingFileIsEmpty() throws {
        #expect(try temporaryStore().load() == HabitArchive())
    }

    @Test func roundTrip() throws {
        let store = try temporaryStore()
        var archive = HabitArchive()
        archive.active = ["a", "b"]
        archive.custom = [Habit(id: "b", name: "B", question: "B?", category: "Mine", detail: .amount, unit: "cups")]
        archive.answers["2027-01-01"] = [
            "a": HabitAnswer(yes: true, amount: 2.5, minutes: nil),
            "b": HabitAnswer(yes: false, amount: nil, minutes: 1365)
        ]
        archive.zones["2027-01-01"] = "America/New_York"
        archive.simulatedDays = ["2027-01-02"]
        try store.save(archive)
        try store.save(archive) // replacing an existing file works too
        #expect(try store.load() == archive)
        var url = store.fileURL
        url.removeAllCachedResourceValues()
        #expect(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true)
        let files = try FileManager.default.contentsOfDirectory(atPath: store.fileURL.deletingLastPathComponent().path)
        #expect(files == ["mark-e-journal.json"])
    }

    @Test func damagedFileIsSetAside() throws {
        let store = try temporaryStore()
        try Data("{".utf8).write(to: store.fileURL)
        #expect(try store.load() == HabitArchive())
        let folder = store.fileURL.deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        let kept = try #require(files.first { $0.hasPrefix("mark-e-journal.corrupt-") && $0.hasSuffix(".json") })
        #expect(try Data(contentsOf: folder.appendingPathComponent(kept)) == Data("{".utf8))
    }

    /// A locked phone refuses the read. That is not damage, and must never cost him his answers.
    @Test func unreadableFileIsKept() throws {
        let store = try temporaryStore()
        var archive = HabitArchive()
        archive.active = ["a"]
        try store.save(archive)
        let before = try Data(contentsOf: store.fileURL)
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: store.fileURL.path)
        #expect(throws: HabitJournalStore.Failure.unreadable) { try store.load() }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.fileURL.path)
        #expect(try Data(contentsOf: store.fileURL) == before)
    }

    @Test func newerVersionIsKept() throws {
        let store = try temporaryStore()
        try Data(#"{"version":2}"#.utf8).write(to: store.fileURL)
        #expect(throws: HabitJournalStore.Failure.newerVersion) { try store.load() }
        #expect(FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    // MARK: Habit list

    @Test(arguments: [("coffee", "Caffeine"), ("beer", "Alcohol"), ("HYDR", "Water")])
    func searchFindsRelatedWords(text: String, name: String) {
        #expect(HabitLibrary.search(text).contains { $0.name == name })
    }

    @Test func searchEdges() {
        #expect(HabitLibrary.search("zzzz").isEmpty)
        #expect(HabitLibrary.search("  ").count == HabitLibrary.all.count)
    }

    @Test func libraryIsWellFormed() {
        let ids = HabitLibrary.all.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(HabitLibrary.all.allSatisfy { !$0.name.isEmpty && $0.question.hasSuffix("?") })
        #expect(HabitLibrary.automatic.map(\.id) == [HabitLibrary.sleptShort, HabitLibrary.workedOut])
        #expect(HabitArchive().active.isEmpty)
    }
}
