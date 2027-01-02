import Foundation
import Testing
@testable import Trio

@MainActor @Suite("Habit journal model") struct HabitJournalModelTests {
    let folder: URL
    let store: HabitJournalStore
    let defaults: UserDefaults
    let newYork = TimeZone(identifier: "America/New_York")!

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        store = HabitJournalStore(fileURL: folder.appendingPathComponent("mark-e-journal.json"))
        defaults = UserDefaults(suiteName: "journal-" + UUID().uuidString)!
    }

    func model(_ readings: @escaping (Date) async throws -> [(Date, Double)] = { _ in [] }) -> HabitJournalModel {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = newYork
        return HabitJournalModel(store: store, defaults: defaults, calendar: { calendar }, readings: readings)
    }

    func date(_ text: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = newYork
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text)!
    }

    func refresh(
        _ model: HabitJournalModel,
        _ now: String,
        sleep: WhoopRecovery? = nil,
        workouts: [String] = [],
        readAt: String? = nil,
        simulated: Bool = false
    ) async {
        await model.refresh(
            now: date(now),
            sleep: sleep,
            workouts: workouts.map {
                WorkoutReview.Session(id: $0, start: date($0), end: date($0) + 3600, name: "Weightlifting")
            },
            workoutsReadAt: readAt.map(date),
            simulated: simulated
        )
    }

    func sleep(_ hours: Double?, ended: String) -> WhoopRecovery {
        WhoopRecovery(night: date(ended), readAt: date(ended), sleepHours: hours)
    }

    func answer(_ model: HabitJournalModel, _ id: String, _ day: String) -> Bool? {
        model.archive.answers[day]?[id]?.yes
    }

    // MARK: From WHOOP

    @Test func sleepGoesToTheDayItEnded() async {
        let model = model()
        await refresh(model, "2027-01-02 08:00", sleep: sleep(6.4, ended: "2027-01-02 07:10"))
        #expect(answer(model, HabitLibrary.sleptShort, "2027-01-02") == true)
        // Woke before the 6 AM edge: still the sleep before this date's glucose.
        await refresh(model, "2027-01-03 08:00", sleep: sleep(7.0, ended: "2027-01-03 05:30"))
        #expect(answer(model, HabitLibrary.sleptShort, "2027-01-03") == false)
        await refresh(model, "2027-01-04 08:00", sleep: sleep(nil, ended: "2027-01-04 07:10"))
        #expect(answer(model, HabitLibrary.sleptShort, "2027-01-04") == nil)
    }

    @Test func workoutYesAndNo() async {
        let model = model()
        await refresh(model, "2027-01-01 12:00")
        await refresh(model, "2027-01-02 12:00", workouts: ["2027-01-01 17:00"], readAt: "2027-01-02 11:59")
        #expect(answer(model, HabitLibrary.workedOut, "2027-01-01") == true)
        #expect(answer(model, HabitLibrary.workedOut, "2027-01-02") == nil) // not over yet

        await refresh(model, "2027-01-03 12:00", readAt: "2027-01-03 05:59")
        #expect(answer(model, HabitLibrary.workedOut, "2027-01-02") == nil) // read before the day ended
        await refresh(model, "2027-01-03 12:00", readAt: nil)
        #expect(answer(model, HabitLibrary.workedOut, "2027-01-02") == nil) // never read live
        await refresh(model, "2027-01-03 12:00", readAt: "2027-01-03 06:00")
        #expect(answer(model, HabitLibrary.workedOut, "2027-01-02") == false)
    }

    /// It starts empty: nothing from before the first day is filled in.
    @Test func daysBeforeTheFirstAreLeftAlone() async {
        let start = date("2026-12-20 06:00")
        let model = model { _ in (0 ..< 288 * 14).map { (start.addingTimeInterval(Double($0) * 300), 100) } }
        await refresh(model, "2027-01-02 12:00", workouts: ["2026-12-30 17:00"], readAt: "2027-01-02 11:59")
        #expect(model.archive.summaries.isEmpty)
        #expect(model.archive.answers.isEmpty)
    }

    // MARK: Glucose

    @Test func finishedDaysAreSummarized() async {
        let start = date("2027-01-01 06:00")
        let model = model { _ in (0 ..< 288).map { (start.addingTimeInterval(Double($0) * 300), 100) } }
        await refresh(model, "2027-01-01 12:00")
        #expect(model.archive.summaries.isEmpty)
        await refresh(model, "2027-01-02 12:00")
        #expect(model.archive.summaries["2027-01-01"]?.inRange == 100)
        #expect(model.archive.zones["2027-01-01"] == "America/New_York")
        #expect((try? store.load()) == model.archive)
    }

    @Test func simulatorDaysMarked() async {
        let start = date("2027-01-01 06:00")
        let model = model { _ in (0 ..< 288).map { (start.addingTimeInterval(Double($0) * 300), 100) } }
        await refresh(model, "2027-01-01 12:00", simulated: true)
        #expect(model.archive.simulatedDays == ["2027-01-01"])
        await refresh(model, "2027-01-02 12:00")
        #expect(model.archive.summaries.isEmpty)
        #expect(model.archive.simulatedDays == ["2027-01-01"])
    }

    /// He can tap Save while glucose is still being read.
    @Test func answersSavedDuringARefreshSurvive() async {
        var saved: (() -> Void)?
        let model = model { _ in
            await MainActor.run { saved?() }
            return []
        }
        await refresh(model, "2027-01-02 11:00")
        #expect(model.setActive(["creatine"]))
        saved = {
            _ = model.save(
                ["creatine": HabitAnswer(yes: true)],
                for: HabitDay(key: "2027-01-02"),
                now: self.date("2027-01-02 12:00")
            )
        }
        await refresh(model, "2027-01-02 12:00", sleep: sleep(6, ended: "2027-01-02 07:00"))
        #expect(answer(model, "creatine", "2027-01-02") == true)
        #expect(answer(model, HabitLibrary.sleptShort, "2027-01-02") == true)
    }

    // MARK: Saving

    @Test func savingKeepsOtherAnswers() async {
        let model = model()
        await refresh(model, "2027-01-02 08:00", sleep: sleep(6, ended: "2027-01-02 07:00"))
        let day = HabitDay(key: "2027-01-02")
        let now = date("2027-01-02 12:00")
        #expect(model.setActive(["creatine", "water"]))
        #expect(model.save(["creatine": HabitAnswer(yes: true), "water": HabitAnswer(yes: true)], for: day, now: now))
        #expect(model.setActive(["water"]))
        // Water is cleared, creatine is no longer asked about, sleep is WHOOP's and cannot be typed over.
        #expect(model.save([HabitLibrary.sleptShort: HabitAnswer(yes: false)], for: day, now: now))
        #expect(answer(model, "creatine", day.key) == true)
        #expect(answer(model, "water", day.key) == nil)
        #expect(answer(model, HabitLibrary.sleptShort, day.key) == true)
        #expect((try? store.load()) == model.archive)
    }

    @Test func oldAndFutureDaysCannotBeSaved() {
        let model = model()
        let now = date("2027-01-20 12:00")
        #expect(model.save([:], for: HabitDay(key: "2027-01-06"), now: now))
        #expect(!model.save([:], for: HabitDay(key: "2027-01-05"), now: now))
        #expect(!model.save([:], for: HabitDay(key: "2027-01-21"), now: now))
    }

    @Test func failedSaveKeepsOldAnswers() throws {
        let model = model()
        #expect(model.setActive(["water"]))
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        #expect(!model.setActive(["water", "creatine"]))
        #expect(model.problem != nil)
        #expect(model.archive.active == ["water"])
    }

    @Test func unreadableFileBlocksSaving() async throws {
        var archive = HabitArchive()
        archive.active = ["water"]
        try store.save(archive)
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: store.fileURL.path)
        let model = model()
        #expect(model.problem != nil)
        #expect(!model.setActive(["creatine"]))
        #expect(model.morningDay(
            now: date("2027-01-02 08:00"),
            glucose: (110, date("2027-01-02 07:58")),
            somethingOpen: false,
            alertShowing: false
        ) == nil)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.fileURL.path)
        await refresh(model, "2027-01-02 12:00")
        #expect(model.problem == nil)
        #expect(model.archive.active == ["water"])
        #expect(model.setActive(["creatine"]))
    }

    @Test func customNamesAreChecked() throws {
        let model = model()
        #expect(model.addCustom(name: "  ", detail: .none) == nil)
        #expect(model.addCustom(name: " caffeine ", detail: .none)?.id == "caffeine")
        #expect(model.archive.custom.isEmpty)
        let long = try #require(model.addCustom(name: String(repeating: "a", count: 80), detail: .amount))
        #expect(long.name.count == 60)
        #expect(model.habit(long.id) == long)
        #expect(model.addCustom(name: long.name.uppercased(), detail: .none)?.id == long.id)
        #expect(model.archive.custom.count == 1)
    }

    @Test func typedAnswersLeaveOutTheRest() async {
        let model = model()
        await refresh(model, "2027-01-02 08:00", sleep: sleep(6, ended: "2027-01-02 07:00"))
        let day = HabitDay(key: "2027-01-02")
        #expect(!model.answered(day)) // only WHOOP's row
        #expect(model.setActive(["creatine", "water"]))
        #expect(model.save(["creatine": HabitAnswer(yes: false)], for: day, now: date("2027-01-02 12:00")))
        #expect(model.answered(day))
        #expect(model.setActive(["water"]))
        #expect(model.typed(day).isEmpty)
        #expect(model.answered(day))
    }

    /// A Journal page left open must take in what the morning page saved, and keep only his own edits.
    @Test func openPageTakesInNewerAnswers() {
        let model = model()
        let yes = HabitAnswer(yes: true), no = HabitAnswer(yes: false)
        #expect(model.setActive(["water", "creatine"]))
        // Saved elsewhere while this page sat open and untouched.
        #expect(model.merged([:], from: [:], to: ["water": yes]) == ["water": yes])
        // His unsaved creatine edit stays, and water still comes in.
        #expect(model.merged(["creatine": no], from: [:], to: ["water": yes]) == ["creatine": no, "water": yes])
        // An answer he changed here wins over the saved one.
        #expect(model.merged(["water": no], from: ["water": yes], to: ["water": yes]) == ["water": no])
        #expect(model.merged([:], from: ["water": yes], to: ["water": yes]) == [:])
        // A habit taken off the list leaves the page, edited or not.
        #expect(model.setActive(["water"]))
        #expect(model.merged(["creatine": no], from: [:], to: [:]) == [:])
    }

    @Test func draftsComeBack() {
        let model = model()
        let day = HabitDay(key: "2027-01-01")
        #expect(model.opening(day).isEmpty)
        #expect(model.setActive(["water"]))
        // Creatine was taken off the list after the alarm.
        model.drafts[day.key] = ["water": HabitAnswer(yes: true), "creatine": HabitAnswer(yes: true)]
        #expect(model.opening(day) == ["water": HabitAnswer(yes: true)])
    }

    /// Left open overnight, the page must not call an older day yesterday.
    @Test func morningTitleNamesTheDay() {
        let model = model()
        let day = HabitDay(key: "2027-01-01")
        #expect(model.morningTitle(day, now: date("2027-01-02 05:30")).hasPrefix("Yesterday, "))
        #expect(model.morningTitle(day, now: date("2027-01-02 09:00")).hasPrefix("Yesterday, "))
        let later = model.morningTitle(day, now: date("2027-01-03 09:00"))
        #expect(!later.contains("Yesterday"))
        #expect(later.contains("1"))
    }

    @Test func impactWords() {
        func impact(_ level: HabitImpact.Level, _ points: Double?) -> HabitImpact {
            HabitImpact(id: "h", level: level, points: points, yes: nil, no: nil, yesDays: 0, noDays: 0)
        }
        #expect(impact(.locked(yesNeeded: 1, noNeeded: 0), nil).label == "Needs 1 more yes day")
        #expect(impact(.locked(yesNeeded: 5, noNeeded: 2), nil).label == "Needs 5 more yes days and 2 more no days")
        #expect(impact(.early, -12.4).pointsText == "-12 points")
        #expect(impact(.early, 1.2).pointsText == "+1 point")
        #expect(impact(.early, -0.2).pointsText == "0 points")
        #expect(impact(.early, nil).pointsText == nil)
    }

    // MARK: Opening

    @Test func opensOncePerMorning() {
        let model = model()
        let now = date("2027-01-02 08:00")
        func day() -> HabitDay? {
            model.morningDay(now: now, glucose: (110, now - 60), somethingOpen: false, alertShowing: false)
        }
        #expect(day()?.key == "2027-01-01")
        model.markShown(HabitDay(key: "2027-01-01"))
        #expect(day() == nil)
        defaults.removeObject(forKey: "journal.lastShown")
        model.openEachMorning = false
        #expect(day() == nil)
        #expect(!self.model().openEachMorning)
    }

    @Test func previewedWorkoutsAreNotLive() async throws {
        let feed = ReviewFeed()
        let file = folder.appendingPathComponent("workouts.csv")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let start = formatter.string(from: Date() - 3600), end = formatter.string(from: Date() - 1800)
        try Data(
            "Cycle timezone,Workout start time,Workout end time,Activity name,Activity Strain\nUTC+00:00,\(start),\(end),Walking,5.0"
                .utf8
        ).write(to: file)
        #expect(await feed.preview(file))
        #expect(feed.checked != nil)
        #expect(feed.liveReadAt == nil)
    }

    @Test func onlyWhoopItselfIsLive() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EmptyWorkoutList.self]
        let access = WhoopRelayAccess("review.example.workers.dev", String(repeating: "a", count: 64))!
        let feed = ReviewFeed(
            relayClient: WhoopRelayClient(configuration: config, accessProvider: { access }),
            relayEnabled: { true }
        )
        await feed.refresh(force: true)
        #expect(feed.sessions.isEmpty)
        #expect(feed.liveReadAt != nil) // an empty list from WHOOP does mean no workouts
        feed.clearSnapshot()
        #expect(feed.liveReadAt == nil)
    }
}

private final class EmptyWorkoutList: URLProtocol {
    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let body = #"{"fetched":"\#(ISO8601DateFormatter().string(from: Date()))","records":[]}"#
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
