import Foundation
import Testing

@testable import Trio

@Suite("WHOOP overnight recovery") struct WhoopRecoveryTests {
    /// Fixed clock, so "today" never depends on when the suite runs.
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private func reading(
        night: Date,
        readAt: Date,
        restingHeartRate: Double? = 52,
        respiratoryRate: Double? = 14.5,
        oxygenSaturation: Double? = 0.96,
        sleepHours: Double? = 7.2
    ) -> WhoopRecovery {
        WhoopRecovery(
            night: night,
            readAt: readAt,
            restingHeartRate: restingHeartRate,
            respiratoryRate: respiratoryRate,
            oxygenSaturation: oxygenSaturation,
            sleepHours: sleepHours
        )
    }

    // MARK: Dosing

    @Test("Recovery never changes insulin while no factor is approved") func recoveryChangesNoInsulin() {
        #expect(WhoopRecovery.approvedForDosing == false)

        let now = date(30, 7)
        let fresh = reading(night: date(30, 6), readAt: now)
        #expect(WhoopRecovery.percent(for: fresh, now: now, calendar: calendar) == 100)
        #expect(WhoopRecovery.percent(for: nil, now: now, calendar: calendar) == 100)

        // A terrible night and a perfect one both leave insulin alone.
        let bad = reading(
            night: date(30, 6),
            readAt: now,
            restingHeartRate: 95,
            respiratoryRate: 22,
            oxygenSaturation: 0.88,
            sleepHours: 3
        )
        let good = reading(
            night: date(30, 6),
            readAt: now,
            restingHeartRate: 42,
            respiratoryRate: 12,
            oxygenSaturation: 0.99,
            sleepHours: 9
        )
        #expect(WhoopRecovery.percent(for: bad, now: now, calendar: calendar) == 100)
        #expect(WhoopRecovery.percent(for: good, now: now, calendar: calendar) == 100)
    }

    // MARK: Freshness

    @Test("Only this morning's reading of last night counts as fresh") func freshnessNeedsBothHalves() {
        let now = date(30, 9)

        #expect(reading(night: date(30, 6), readAt: date(30, 7)).isFresh(now: now, calendar: calendar))
        // Read today, but describing a night WHOOP wrote days late.
        #expect(!reading(night: date(27, 6), readAt: date(30, 7)).isFresh(now: now, calendar: calendar))
        // Last night, but the app has not looked since before it.
        #expect(!reading(night: date(30, 6), readAt: date(28, 7)).isFresh(now: now, calendar: calendar))
        // A clock fault that puts the read ahead of now.
        #expect(!reading(night: date(30, 6), readAt: date(30, 11)).isFresh(now: date(30, 10), calendar: calendar))
    }

    @Test("Nothing by noon is reported as a miss, not as silence") func deadlineReportsAMiss() {
        let beforeNoon = date(30, 9)
        let afterNoon = date(30, 13)

        let early = WhoopRecovery.staleReason(for: nil, now: beforeNoon, calendar: calendar)
        #expect(early?.contains("not been read yet") == true)

        let late = WhoopRecovery.staleReason(for: nil, now: afterNoon, calendar: calendar)
        #expect(late?.contains("No recovery from last night") == true)

        // Either way insulin is unchanged, which is the part that matters.
        #expect(WhoopRecovery.percent(for: nil, now: afterNoon, calendar: calendar) == 100)
    }

    @Test("A fresh, usable reading has nothing to explain away") func freshReadingHasNoStaleReason() {
        let now = date(30, 8)
        let fresh = reading(night: date(30, 6), readAt: date(30, 7))
        #expect(WhoopRecovery.staleReason(for: fresh, now: now, calendar: calendar) == nil)
    }

    @Test("An old saved reading reads the same as having none yet") func staleReadingIsNotLastNight() {
        let now = date(30, 8)
        let old = reading(night: date(27, 6), readAt: date(27, 7))
        // It only means that today's is not in yet, so it reads the same as having none.
        #expect(
            WhoopRecovery.staleReason(for: old, now: now, calendar: calendar)
                == WhoopRecovery.staleReason(for: nil, now: now, calendar: calendar)
        )
    }

    // MARK: Plausibility

    @Test("Implausible values are dropped, not clamped") func implausibleValuesAreDropped() {
        let now = date(30, 7)
        // Resting HR of 0 (strap off), SpO2 given as 96 instead of 0.96, 30 hours of sleep.
        let junk = reading(
            night: date(30, 6),
            readAt: now,
            restingHeartRate: 0,
            respiratoryRate: 14.5,
            oxygenSaturation: 96,
            sleepHours: 30
        ).checked

        #expect(junk.restingHeartRate == nil)
        #expect(junk.oxygenSaturation == nil)
        #expect(junk.sleepHours == nil)
        #expect(junk.respiratoryRate == 14.5) // the one good value is kept
        #expect(junk.hasAnyValue)
    }

    @Test("A reading with nothing usable left is reported, not shown as data") func emptyReadingIsReported() {
        let now = date(30, 13)
        let empty = reading(
            night: date(30, 6),
            readAt: date(30, 7),
            restingHeartRate: 0,
            respiratoryRate: 0,
            oxygenSaturation: 0,
            sleepHours: nil
        )
        #expect(!empty.checked.hasAnyValue)
        #expect(WhoopRecovery.staleReason(for: empty, now: now, calendar: calendar)?.contains("nothing usable") == true)
        #expect(WhoopRecovery.percent(for: empty, now: now, calendar: calendar) == 100)
    }

    @Test("Not-a-number never passes the plausibility check") func nanIsNotPlausible() {
        #expect(WhoopRecovery.plausible(Double.nan, in: WhoopRecovery.plausibleRestingHeartRate) == nil)
        #expect(WhoopRecovery.plausible(Double.infinity, in: WhoopRecovery.plausibleSleepHours) == nil)
        #expect(WhoopRecovery.plausible(nil, in: WhoopRecovery.plausibleRespiratoryRate) == nil)
        #expect(WhoopRecovery.plausible(52, in: WhoopRecovery.plausibleRestingHeartRate) == 52)
    }

    @Test("A reading survives a round trip through storage") func readingRoundTrips() throws {
        let original = reading(night: date(30, 6), readAt: date(30, 7))
        let data = try JSONEncoder().encode(original)
        let back = try JSONDecoder().decode(WhoopRecovery.self, from: data)
        #expect(back == original)
    }

    // MARK: Main sleep

    private func span(_ startDay: Int, _ startHour: Int, _ endDay: Int, _ endHour: Int) -> DateInterval {
        DateInterval(start: date(startDay, startHour), end: date(endDay, endHour))
    }

    @Test("Two nights in the window are not added together") func twoNightsAreNotSummed() {
        let spans = [span(28, 23, 29, 7), span(29, 23, 30, 6)]
        let sleep = WhoopRecovery.mainSleep(from: spans, now: date(30, 8), calendar: calendar)
        #expect(sleep?.hours == 7)
        #expect(sleep?.start == date(29, 23))
        #expect(sleep?.end == date(30, 6))
    }

    @Test("Before tonight's sleep has synced, yesterday's night is not returned") func olderNightIsNotReturned() {
        #expect(WhoopRecovery.mainSleep(from: [span(28, 23, 29, 7)], now: date(30, 6), calendar: calendar) == nil)
        #expect(WhoopRecovery.mainSleep(from: [], now: date(30, 6), calendar: calendar) == nil)
    }

    @Test("A later nap does not replace the night") func napDoesNotReplaceNight() {
        let sleep = WhoopRecovery.mainSleep(
            from: [span(29, 23, 30, 6), span(30, 14, 30, 15)],
            now: date(30, 16),
            calendar: calendar
        )
        #expect(sleep?.hours == 7)
        #expect(sleep?.end == date(30, 6))
    }

    @Test("Time awake in the night is left out without splitting the night") func wakingDoesNotSplitNight() {
        let sleep = WhoopRecovery.mainSleep(from: [span(30, 3, 30, 7), span(29, 22, 30, 1)], now: date(30, 8), calendar: calendar)
        #expect(sleep?.hours == 7)
        #expect(sleep?.start == date(29, 22))
    }

    @Test("Overlapping records of the same sleep are counted once") func overlapIsCountedOnce() {
        let sleep = WhoopRecovery.mainSleep(
            from: [span(29, 23, 30, 6), span(30, 0, 30, 5), span(30, 5, 30, 7)],
            now: date(30, 8),
            calendar: calendar
        )
        #expect(sleep?.hours == 8)
    }

    // MARK: The Mac mini

    /// Exactly what West's `/api/health/recovery` sends. The night ended Dec 30, 06:00 Berlin time.
    private func macNight(
        end: String = "2026-12-30T05:00:00.120Z",
        state: String = "SCORED",
        score: String = "41"
    ) throws -> WhoopMacAnswer {
        let json = """
        {"night":"\(end)","scoreState":"\(state)",
         "values":{"recoveryScore":\(score),"hrvMs":62.5,"restingHeartRate":55,"respiratoryRate":15.2,
                   "oxygenPercent":96,"skinTempC":33.4,"sleepHours":7.1},
         "normal":{"recoveryScore":60,"hrvMs":80,"restingHeartRate":50,"respiratoryRate":15,
                   "oxygenPercent":95,"skinTempC":33,"sleepHours":null}}
        """
        return try .night(WhoopAPIV2.decoder().decode(WhoopMacRecovery.self, from: Data(json.utf8)))
    }

    @Test("A scored night from the Mac is used, in the app's own units") func scoredNightIsUsed() throws {
        let now = date(30, 8)
        let answer = try macNight()
        let reading = try #require(answer.reading(now: now, calendar: calendar))
        #expect(reading.source == .whoop)
        #expect(reading.recoveryScore == 41)
        #expect(reading.hrvMS == 62.5)
        #expect(reading.oxygenSaturation == 0.96)
        #expect(reading.skinTempCelsius == 33.4)
        #expect(reading.usual?.recoveryScore == 60)
        #expect(reading.usual?.oxygenSaturation == 0.95)
        #expect(reading.usual?.sleepHours == nil)
        #expect(reading.isFresh(now: now, calendar: calendar))
        #expect(answer.isFinal(now: now, calendar: calendar))
        #expect(answer.note(now: now, calendar: calendar) == nil)
    }

    @Test("Recovery from the Mac changes no insulin either") func macRecoveryChangesNoInsulin() throws {
        let now = date(30, 8)
        for score in ["1", "41", "99"] {
            let reading = try macNight(score: score).reading(now: now, calendar: calendar)
            #expect(WhoopRecovery.percent(for: reading, now: now, calendar: calendar) == 100)
        }
    }

    @Test("A score still pending is not used, and the app keeps asking") func pendingIsNotUsed() throws {
        let now = date(30, 8)
        let answer = try macNight(state: "PENDING_SCORE", score: "null")
        #expect(answer.reading(now: now, calendar: calendar) == nil)
        #expect(!answer.isFinal(now: now, calendar: calendar))
        #expect(answer.note(now: now, calendar: calendar)?.contains("still scoring") == true)
    }

    @Test("An older night from the Mac is never shown as last night") func olderMacNightIsRefused() throws {
        let now = date(31, 8)
        let answer = try macNight()
        #expect(answer.reading(now: now, calendar: calendar) == nil)
        #expect(!answer.isFinal(now: now, calendar: calendar))
        #expect(answer.note(now: now, calendar: calendar)?.contains("not finished") == true)
    }

    @Test("A night WHOOP could not score stops the asking and says so") func unscorableIsFinal() throws {
        let now = date(30, 8)
        let answer = try macNight(state: "UNSCORABLE", score: "null")
        #expect(answer.reading(now: now, calendar: calendar) == nil)
        #expect(answer.isFinal(now: now, calendar: calendar))
        #expect(answer.note(now: now, calendar: calendar)?.contains("could not score") == true)
    }

    @Test("An unreachable Mac is asked again, and one never set up is not") func macFailures() {
        let now = date(30, 8)
        for answer in [WhoopMacAnswer.unreachable, .failed] {
            #expect(answer.reading(now: now, calendar: calendar) == nil)
            #expect(!answer.isFinal(now: now, calendar: calendar))
            #expect(answer.note(now: now, calendar: calendar) != nil)
        }
        #expect(WhoopMacAnswer.notSetUp.isFinal(now: now, calendar: calendar))
        #expect(WhoopMacAnswer.unreachable.note(now: now, calendar: calendar)?.contains("Tailscale") == true)
    }

    @Test("Relay rate limit and auth/availability answers never claim Tailscale and remain retryable") func relayAnswers() throws {
        let now = date(30, 8)
        let retryAt = date(30, 8).addingTimeInterval(180)
        let limited = WhoopMacAnswer.rateLimited(retryAt: retryAt, message: "WHOOP rate limit reached.")
        let authRequired = WhoopMacAnswer.relayAuthRequired("WHOOP sign-in expired.")
        let unavailable = WhoopMacAnswer.relayUnavailable("Relay is not configured.")

        for answer in [limited, authRequired, unavailable] {
            #expect(answer.reading(now: now, calendar: calendar) == nil)
            #expect(!answer.isFinal(now: now, calendar: calendar))
            let note = try #require(answer.note(now: now, calendar: calendar))
            #expect(!note.contains("Tailscale"))
        }
        let limitedNote = try #require(limited.note(now: now, calendar: calendar))
        #expect(limitedNote.contains("WHOOP rate limit reached."))
        #expect(limitedNote.contains("Try again after"))
    }

    @Test("An implausible WHOOP value is dropped and the rest kept") func implausibleMacValueIsDropped() throws {
        let reading = try macNight(score: "410").reading(now: date(30, 8), calendar: calendar)
        #expect(reading?.recoveryScore == nil)
        #expect(reading?.hrvMS == 62.5)
    }

    @Test("A reading saved before this version still loads") func olderSavedReadingLoads() throws {
        let saved = #"{"night":820000000,"readAt":820003600,"restingHeartRate":52}"#
        let reading = try JSONDecoder().decode(WhoopRecovery.self, from: Data(saved.utf8))
        #expect(reading.restingHeartRate == 52)
        #expect(reading.source == nil)
        #expect(reading.recoveryScore == nil)
    }

    @Test("The Mac's address must be https") func macAddress() {
        let expected = URL(string: "https://mac.example.ts.net/api/health/recovery")
        #expect(WhoopMacAnswer.url(from: " mac.example.ts.net ") == expected)
        #expect(WhoopMacAnswer.url(from: "https://mac.example.ts.net/") == expected)
        #expect(WhoopMacAnswer.url(from: "http://mac.example.ts.net") == nil)
        #expect(WhoopMacAnswer.url(from: "") == nil)
        #expect(WhoopMacAnswer.url(from: "not an address") == nil)
    }

    @Test("Each value is compared with the usual one at the precision shown") func comparedWithUsual() {
        #expect(WhoopRecovery.comparison(41, usual: 60) == "19 below usual")
        #expect(WhoopRecovery.comparison(55.4, usual: 50) == "5 above usual")
        #expect(WhoopRecovery.comparison(50.2, usual: 49.9) == "Same as usual")
        #expect(WhoopRecovery.comparison(7.1, usual: 7.6, digits: 1) == "0.5 below usual")
        #expect(WhoopRecovery.comparison(41, usual: nil) == nil)
        #expect(WhoopRecovery.comparison(nil, usual: 60) == nil)
    }

    // MARK: The morning card

    private func scored(_ score: Double?, usual: Double?) -> WhoopRecovery {
        var reading = reading(night: date(30, 6), readAt: date(30, 8))
        reading.recoveryScore = score
        reading.usual = .init(recoveryScore: usual)
        return reading
    }

    @Test("The card says in plain words how the score compares") func summaryInPlainWords() {
        #expect(scored(41, usual: 60).summary == "Lower than your usual.")
        #expect(scored(80, usual: 60).summary == "Higher than your usual.")
        #expect(scored(55, usual: 60).summary == "About your usual.")
        #expect(scored(55, usual: nil).summary == "Not enough nights yet to know your usual.")
        #expect(scored(nil, usual: 60).summary == nil)
    }

    @Test("The one-line summary leaves out what is missing") func glanceLeavesOutMissing() {
        var reading = scored(41, usual: 60)
        reading.hrvMS = 61.6
        reading.restingHeartRate = 55
        reading.sleepHours = 7.1
        #expect(reading.atAGlance == "HRV 62 · Resting HR 55 · Slept 7.1 h")
        reading.hrvMS = nil
        #expect(reading.atAGlance == "Resting HR 55 · Slept 7.1 h")
        reading.restingHeartRate = nil
        reading.sleepHours = nil
        #expect(reading.atAGlance == nil)
    }

    @Test("The notice names what is off, and stays silent otherwise") func unusualNotice() {
        var reading = scored(20, usual: 60)
        #expect(reading.unusualNote == nil)
        reading.unlikeUsual = []
        #expect(reading.unusualNote == nil)
        reading.unlikeUsual = ["restingHeartRate", "hrvMs", "somethingNewer"]
        #expect(reading.unusualSignals == "Not like your usual: resting heart rate is up, HRV is down.")
        #expect(reading.unusualNote?.hasPrefix("Not like your usual: resting heart rate is up, HRV is down. A hard day") == true)
        #expect(WhoopRecovery.percent(for: reading, now: date(30, 8), calendar: calendar) == 100)
    }

    @Test("The trend and notice come through from the Mac, and an older Mac page still works") func trendFromMac() throws {
        let json = #"""
        {"night":"2026-12-30T05:00:00.120Z","scoreState":"SCORED",
         "values":{"recoveryScore":41},"normal":{"recoveryScore":60},
         "recent":[{"night":"2026-12-29T05:00:00.000Z","recoveryScore":null},
                   {"night":"2026-12-30T05:00:00.120Z","recoveryScore":41}],
         "unlikeUsual":["hrvMs"]}
        """#
        let mac = try WhoopAPIV2.decoder().decode(WhoopMacRecovery.self, from: Data(json.utf8))
        let reading = try #require(WhoopMacAnswer.night(mac).reading(now: date(30, 8), calendar: calendar))
        #expect(reading.recent?.map(\.recoveryScore) == [nil, 41])
        #expect(reading.unlikeUsual == ["hrvMs"])
        let older = try #require(macNight().reading(now: date(30, 8), calendar: calendar))
        #expect(older.recent == nil)
        #expect(older.unusualNote == nil)
    }
}

@Suite("What the WHOOP learner can say about itself") struct WhoopLearningSummaryTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func learner(_ needed: [Double]) -> WhoopLearner {
        var learner = WhoopLearner()
        for (i, value) in needed.enumerated() {
            learner.learn(from: start.addingTimeInterval(Double(i) * 86400), needed: value)
        }
        return learner
    }

    @Test("With nothing learned it says so") func nothingLearned() {
        let summary = WhoopLearner().summary(sessions: [])
        #expect(summary.workouts == 0)
        #expect(summary.kinds.isEmpty)
        #expect(summary.confidence == "Starting value. Nothing learned yet.")
    }

    @Test("After one workout it admits the next could move the cut anywhere") func oneWorkoutIsNotSure() {
        let summary = learner([0.3]).summary(sessions: [])
        #expect(summary.workouts == 1)
        #expect(summary.afterNext == 18 ... 30)
        #expect(summary.confidence == "Still learning. Your next workout could move it to anywhere from 18% to 30%.")
    }

    @Test("Many workouts that agree are called settled") func manyAreSettled() {
        let summary = learner(Array(repeating: 0.09, count: 30)).summary(sessions: [])
        #expect(summary.afterNext == 9 ... 9)
        #expect(summary.confidence == "Settled. One more workout would barely move it.")
    }

    @Test("A few workouts that agree are still too few") func fewAreNotSettled() {
        let summary = learner([0, 0, 0]).summary(sessions: [])
        #expect(summary.afterNext == 0 ... 0)
        #expect(summary.confidence == "Still learning. Too few workouts to be sure.")
    }

    @Test("The range is the truth: the next workout lands inside it") func rangeHolds() {
        let learned = learner([0, 0.12, 0.3, 0, 0.05, 0.22, 0])
        let range = learned.summary(sessions: []).afterNext
        for next in stride(from: 0.0, through: 0.3, by: 0.01) {
            var copy = learned
            copy.learn(from: start.addingTimeInterval(86400 * 99), needed: next)
            #expect(range.contains(copy.cut))
        }
    }

    @Test("Workouts are split by kind, using his later corrections") func splitByKind() {
        var ledger = WhoopSessionLedger()
        let learned = learner([0, 0.12, 0.3])
        for i in 0 ..< 3 {
            let end = start.addingTimeInterval(Double(i) * 86400)
            let id = ledger.recordDetection(start: end.addingTimeInterval(-3600), end: end, label: .cardio)
            if i > 0 { ledger.applyCorrection(localID: id, label: .lifting, at: end) }
        }
        let kinds = learned.summary(sessions: ledger.sessions).kinds
        #expect(kinds.map(\.label) == [.lifting, .cardio])
        #expect(kinds.map(\.workouts) == [2, 1])
        #expect(kinds.map(\.wentLow) == [2, 0])
    }

    @Test("A lesson saved before this version still loads and is counted") func olderLessonLoads() throws {
        let saved = #"{"cut":12,"estimates":[12],"lessons":[{"date":820000000,"cutBefore":10,"cutAfter":12,"reason":"x"}]}"#
        let learner = try JSONDecoder().decode(WhoopLearner.self, from: Data(saved.utf8))
        let kind = try #require(learner.summary(sessions: []).kinds.first)
        #expect(kind.label == .unknown)
        #expect(kind.workouts == 1)
        #expect(kind.wentLow == nil)
    }

    @Test("A low that less insulin could not have prevented is still counted as a low") func lowWithoutNeed() {
        var learner = WhoopLearner()
        learner.learn(from: start, needed: 0, wentLow: true)
        #expect(learner.summary(sessions: []).kinds.first?.wentLow == 1)
        #expect(learner.lessons.first?.reason.hasPrefix("Went under 80, but less insulin") == true)
        learner.learn(from: start.addingTimeInterval(86400), needed: 0, wentLow: false)
        #expect(learner.summary(sessions: []).kinds.first?.wentLow == 1)
        #expect(learner.lessons.first?.reason.hasPrefix("Nothing went low") == true)
    }

    @Test("Dismissing a workout later leaves the cut as if it had never been learned from") func forgetting() throws {
        let needs = [0.12, 0.3, 0, 0.05, 0.22]
        for dropped in needs.indices {
            var learned = learner(needs)
            learned.forget(workoutEnding: start.addingTimeInterval(Double(dropped) * 86400))
            var without = WhoopLearner()
            for (i, need) in needs.enumerated() where i != dropped {
                without.learn(from: start.addingTimeInterval(Double(i) * 86400), needed: need)
            }
            // Undoing every lesson that is left must walk back through the same cuts too.
            while let last = without.lessons.first {
                #expect(learned.cut == without.cut)
                #expect(learned.estimates == without.estimates)
                learned.undo(try #require(learned.lessons.first))
                without.undo(last)
            }
            #expect(learned.cut == WhoopLearner.startingCut)
            #expect(learned.lessons.isEmpty)
        }
    }

    @Test("Forgetting a workout it never learned from changes nothing") func forgettingUnknown() {
        var learned = learner([0.12, 0.3])
        learned.forget(workoutEnding: start.addingTimeInterval(-500))
        #expect(learned == learner([0.12, 0.3]))
    }

    @Test("A hole in the loop record means the insulin is not known") func loopCoverage() {
        let end = start.addingTimeInterval(6 * 3600)
        let every5 = (0 ... 72).map { start.addingTimeInterval(Double($0) * 300) }
        #expect(WhoopWindow.isCovered(byLoops: every5, from: start, to: end))
        #expect(WhoopWindow.isCovered(byLoops: every5.reversed(), from: start, to: end))
        #expect(!WhoopWindow.isCovered(byLoops: [], from: start, to: end))
        let hour = { (h: Double) in self.start.addingTimeInterval(h * 3600) }
        #expect(!WhoopWindow.isCovered(byLoops: every5.filter { $0 < hour(1) || $0 > hour(4) }, from: start, to: end))
        // A hole at either edge counts as well.
        #expect(!WhoopWindow.isCovered(byLoops: every5.filter { $0 > hour(1) }, from: start, to: end))
        #expect(!WhoopWindow.isCovered(byLoops: every5.filter { $0 < hour(5) }, from: start, to: end))
    }

    @Test("With a full memory, undo and dismissal both bring back the cut from before") func fullMemory() throws {
        let needs = Array(repeating: 0.0, count: 24) + Array(repeating: 0.3, count: 16)
        let before = learner(needs)
        #expect(before.estimates.count == WhoopLearner.remembered)
        let after = learner(needs + [0.3])
        #expect(after.cut != before.cut)

        var undone = after
        undone.undo(try #require(after.lessons.first))
        #expect(undone.cut == before.cut)
        #expect(undone.estimates == before.estimates)

        var forgotten = after
        forgotten.forget(workoutEnding: start.addingTimeInterval(Double(needs.count) * 86400))
        #expect(forgotten.cut == before.cut)
        #expect(forgotten.estimates == before.estimates)
    }

    // MARK: How much basal ran

    private func order(_ minute: Double, _ rate: Double? = nil, for minutes: Double? = nil) -> WhoopWindow.BasalOrder {
        WhoopWindow.BasalOrder(date: start.addingTimeInterval(minute * 60), rate: rate, minutes: minutes)
    }

    /// Units over the first hour, with a schedule of 0.6 U/hr.
    private func units(_ orders: [WhoopWindow.BasalOrder]) -> Double {
        WhoopWindow.basal(orders, from: start, to: start.addingTimeInterval(3600)) { _ in 0.6 }.reduce(0) { $0 + $1.units }
    }

    @Test("A loop that leaves the running rate alone still counts its insulin") func quietLoopsCount() {
        let every5 = stride(from: 0.0, to: 60, by: 5)
        let spoken = units(every5.map { order($0, 1.2, for: 30) })
        let quiet = units(every5.map { $0.truncatingRemainder(dividingBy: 30) == 0 ? order($0, 1.2, for: 30) : order($0) })
        #expect(abs(spoken - 1.2) < 0.001)
        #expect(abs(quiet - 1.2) < 0.001)
    }

    @Test("A rate that runs out or is cancelled hands back to the schedule") func scheduleTakesOver() {
        let every5 = Array(stride(from: 5.0, to: 60, by: 5))
        // Half an hour at 1.2, then half an hour at 0.6.
        #expect(abs(units([order(0, 1.2, for: 30)] + every5.map { order($0) }) - 0.9) < 0.001)
        // Cancelled after 15 minutes.
        #expect(abs(units([order(0, 1.2, for: 60), order(15, 0, for: 0)] + [order(40)]) - 0.75) < 0.001)
        // Nothing set at all is the schedule, and a real zero rate is no insulin.
        #expect(abs(units([order(0)] + every5.map { order($0) }) - 0.6) < 0.001)
        #expect(units([order(0, 0, for: 60), order(30)]) == 0)
    }

    @Test("A rate set before the workout ended counts only from then on") func rateFromBefore() {
        #expect(abs(units([order(-30, 1.2, for: 60), order(5), order(30)]) - 0.9) < 0.001)
        #expect(units([]) == 0)
        // No loop until 25 minutes in: the schedule ran until then.
        #expect(abs(units([order(25, 1.2, for: 60)]) - 0.95) < 0.001)
    }
}
