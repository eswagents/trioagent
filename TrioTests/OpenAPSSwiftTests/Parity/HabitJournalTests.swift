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

    @Test(arguments: [("coffee", "Caffeine"), ("beer", "Alcohol"), ("HYDR", "Water")]) func searchFindsRelatedWords(
        text: String,
        name: String
    ) {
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

    // MARK: Day summaries

    /// One reading in each of the first `slots` five-minute slots of a day.
    func readings(_ key: String, slots: Int, value: Double = 100, offset: Double = 60) -> [(Date, Double)] {
        let start = day(key).window(in: newYork).start
        return (0 ..< slots).map { (start.addingTimeInterval(Double($0) * 300 + offset), value) }
    }

    func summary(_ key: String, _ readings: [(Date, Double)], now: Date? = nil) -> HabitDaySummary? {
        HabitDaySummary.make(
            day: day(key),
            zone: newYork,
            readings: readings,
            now: now ?? day(key).window(in: newYork).end
        )
    }

    @Test func summaryNeedsSeventyPercent() {
        #expect(summary("2027-01-01", readings("2027-01-01", slots: 201)) == nil)
        #expect(summary("2027-01-01", readings("2027-01-01", slots: 202))?.readings == 202)
    }

    @Test func clockChangeUsesRealLength() {
        #expect(summary("2027-03-13", readings("2027-03-13", slots: 193)) == nil)
        #expect(summary("2027-03-13", readings("2027-03-13", slots: 194)) != nil)
    }

    @Test func duplicatesCountOnce() {
        let once = readings("2027-01-01", slots: 250)
        let twice = once + readings("2027-01-01", slots: 250, offset: 200)
        #expect(summary("2027-01-01", twice) == summary("2027-01-01", once))
        #expect(
            summary("2027-01-01", readings("2027-01-01", slots: 150) + readings("2027-01-01", slots: 150, offset: 200)) ==
                nil
        )
    }

    @Test func unfinishedDayIsSkipped() {
        let end = day("2027-01-01").window(in: newYork).end
        #expect(summary("2027-01-01", readings("2027-01-01", slots: 280), now: end - 60) == nil)
        #expect(summary("2027-01-01", readings("2027-01-01", slots: 280), now: end) != nil)
    }

    @Test func otherDaysAndBadReadingsAreLeftOut() {
        let good = readings("2027-01-01", slots: 250)
        let noise = readings("2026-12-31", slots: 288, value: 300) + readings("2027-01-02", slots: 10, value: 300)
            + [(good[0].0, 0), (good[1].0, .nan)]
        #expect(summary("2027-01-01", good + noise) == summary("2027-01-01", good))
    }

    @Test func rangeEdges() throws {
        let values: [Double] = [69, 70, 180, 181]
        let mixed = readings("2027-01-01", slots: 288).enumerated().map { ($1.0, values[$0 % 4]) }
        let result = try #require(summary("2027-01-01", mixed))
        #expect(result.inRange == 50)
        #expect(result.below == 25)
        #expect(result.above == 25)
        #expect(result.average == 125)
    }

    /// Midnight is 18 hours in, so slots 216 to 287 are overnight.
    @Test func overnightIsMidnightToSix() throws {
        let split = readings("2027-01-01", slots: 288).enumerated().map { ($1.0, $0 >= 216 ? 200.0 : 100.0) }
        let result = try #require(summary("2027-01-01", split))
        #expect(result.overnightInRange == 0)
        #expect(result.inRange == 75)
        #expect(summary("2027-01-01", readings("2027-01-01", slots: 216))?.overnightInRange == nil)
    }

    func saved(_ inRange: Double, readings: Int = 280) -> HabitDaySummary {
        HabitDaySummary(
            readings: readings, coverage: 1, inRange: inRange, below: 5, above: 95 - inRange,
            average: 140, overnightInRange: inRange
        )
    }

    /// Trio deletes readings at 90 days, so an old day read again holds less than what was saved.
    @Test func fewerReadingsNeverReplace() {
        var archive = HabitArchive()
        archive.keep(saved(80, readings: 280), for: day("2027-01-01"))
        archive.keep(saved(10, readings: 210), for: day("2027-01-01"))
        #expect(archive.summaries["2027-01-01"]?.inRange == 80)
        archive.keep(saved(70, readings: 285), for: day("2027-01-01"))
        #expect(archive.summaries["2027-01-01"]?.inRange == 70)
    }

    // MARK: Impacts

    let today = HabitDay(key: "2027-04-01")

    /// Yes days first, then no days, going back from yesterday.
    func archive(_ id: String = "h", yes: [Double], no: [Double]) -> HabitArchive {
        var archive = HabitArchive()
        archive.active = [id]
        add(id, yes: yes, no: no, to: &archive)
        return archive
    }

    func add(_ id: String, yes: [Double], no: [Double], to archive: inout HabitArchive) {
        for (index, value) in (yes + no).enumerated() {
            let key = today.adding(-1 - index).key
            archive.summaries[key] = saved(value)
            archive.answers[key, default: [:]][id] = HabitAnswer(yes: index < yes.count)
        }
    }

    func impact(_ archive: HabitArchive, _ id: String = "h") -> HabitImpact? {
        HabitImpact.all(archive, today: today).first { $0.id == id }
    }

    func alternating(_ a: Double, _ b: Double) -> [Double] { (0 ..< 15).map { $0 % 2 == 0 ? a : b } }

    @Test func blankIsNotNo() {
        var archive = archive(yes: [60], no: [80])
        archive.summaries[today.adding(-9).key] = saved(50)
        archive.answers[today.adding(-9).key] = ["other": HabitAnswer(yes: true)]
        #expect(impact(archive)?.yesDays == 1)
        #expect(impact(archive)?.noDays == 1)
    }

    @Test func answersWithoutGlucoseDoNotCount() {
        var archive = archive(yes: [60], no: [80])
        archive.answers[today.adding(-9).key] = ["h": HabitAnswer(yes: true)]
        #expect(impact(archive)?.yesDays == 1)
    }

    @Test func unlocksAtFive() {
        let locked = impact(archive(yes: [50, 50, 50, 50], no: [80, 80, 80, 80, 80]))
        #expect(locked?.level == .locked(yesNeeded: 1, noNeeded: 0))
        #expect(locked?.points == nil)
        let early = impact(archive(yes: [50, 50, 50, 50, 50], no: [80, 80, 80, 80, 80]))
        #expect(early?.level == .early)
        #expect(early?.points == -30)
        #expect(early?.yes?.days == 5)
        #expect(early?.no?.inRange == 80)
    }

    @Test func earlyUntilBothReachFifteen() {
        #expect(impact(archive(yes: Array(alternating(58, 62).dropLast()), no: alternating(78, 82)))?.level == .early)
    }

    @Test func labelsFromFifteen() throws {
        let clear = try #require(impact(archive(yes: alternating(58, 62), no: alternating(78, 82))))
        #expect(clear.level == .significant)
        #expect(abs((clear.points ?? 0) + 20) < 0.001)
        #expect(impact(archive(yes: alternating(58, 62), no: alternating(60, 64)))?.level == .negligible)
        #expect(impact(archive(yes: alternating(40, 90), no: alternating(45, 95)))?.level == .unclear)
    }

    @Test func onlyNinetyDays() {
        var archive = HabitArchive()
        archive.active = ["h"]
        for back in [90, 91] {
            archive.summaries[today.adding(-back).key] = saved(80)
            archive.answers[today.adding(-back).key] = ["h": HabitAnswer(yes: true)]
        }
        #expect(impact(archive)?.yesDays == 1)
    }

    @Test func simulatedDaysIgnored() {
        var archive = archive(yes: [60, 60], no: [80])
        archive.simulatedDays = [today.adding(-1).key]
        #expect(impact(archive)?.yesDays == 1)
    }

    @Test func harmfulFirst() {
        var archive = HabitArchive()
        archive.active = ["good", "far", "near", "bad"]
        add("good", yes: [90, 90, 90, 90, 90], no: [70, 70, 70, 70, 70], to: &archive)
        for index in 0 ..< 10 {
            let key = today.adding(-1 - index).key
            archive.answers[key]?["bad"] = HabitAnswer(yes: index >= 5)
            if index < 4 || index > 4 { archive.answers[key]?["near"] = HabitAnswer(yes: index < 4) }
            if index == 0 { archive.answers[key]?["far"] = HabitAnswer(yes: true) }
        }
        let asked = HabitImpact.all(archive, today: today).map(\.id).filter { !$0.hasPrefix("auto.") }
        #expect(asked == ["bad", "good", "near", "far"])
    }

    /// Taking a habit off the list keeps what it already showed.
    @Test func removedHabitsKeepTheirImpact() {
        var archive = archive(yes: [50, 50, 50, 50, 50], no: [80, 80, 80, 80, 80])
        archive.active = []
        #expect(impact(archive)?.level == .early)
    }

    // MARK: Morning opening

    struct Morning {
        var now = "2027-01-02 07:00"
        var archive = HabitArchive()
        var lastShown: String? = "2026-12-31"
        var enabled = true
        var glucose: Double? = 110
        var minutesOld = 4.0
        var somethingOpen = false
        var alertShowing = false
    }

    func opens(_ change: (inout Morning) -> Void = { _ in }) -> String? {
        var morning = Morning()
        change(&morning)
        let now = date(morning.now)
        return HabitMorning.day(
            now: now,
            calendar: calendar,
            archive: morning.archive,
            lastShown: morning.lastShown,
            enabled: morning.enabled,
            glucose: morning.glucose.map { ($0, now - morning.minutesOld * 60) },
            somethingOpen: morning.somethingOpen,
            alertShowing: morning.alertShowing
        )?.key
    }

    @Test func opensForYesterday() {
        #expect(opens() == "2027-01-01")
        #expect(opens { $0.lastShown = nil } == "2027-01-01")
        #expect(opens { $0.now = "2027-01-02 15:30" } == "2027-01-01")
    }

    @Test func opensAtEdges() {
        #expect(opens { $0.now = "2027-01-02 05:00" } == "2027-01-01")
        #expect(opens { $0.glucose = 80 } == "2027-01-01")
        #expect(opens { $0.minutesOld = 15 } == "2027-01-01")
    }

    @Test func staysClosed() {
        #expect(opens { $0.now = "2027-01-02 04:59" } == nil)
        #expect(opens { $0.now = "2027-01-02 01:00" } == nil)
        #expect(opens { $0.enabled = false } == nil)
        #expect(opens { $0.lastShown = "2027-01-01" } == nil)
        #expect(opens { $0.archive.answers["2027-01-01"] = ["h": HabitAnswer(yes: false)] } == nil)
        #expect(opens { $0.glucose = 79 } == nil)
        #expect(opens { $0.glucose = nil } == nil)
        #expect(opens { $0.minutesOld = 16 } == nil)
        #expect(opens { $0.somethingOpen = true } == nil)
        #expect(opens { $0.alertShowing = true } == nil)
    }

    /// WHOOP filling in his sleep is not him answering.
    @Test func automaticAnswersDoNotCount() {
        #expect(opens { $0.archive.answers["2027-01-01"] = [HabitLibrary.sleptShort: HabitAnswer(yes: true)] } == "2027-01-01")
    }
}
