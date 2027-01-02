import Foundation

// MARK: - Overnight recovery

/// Last night's recovery signals. WHOOP's own numbers come from Evan's Mac mini, which holds the
/// WHOOP sign-in. Apple Health, where the WHOOP app writes some of them, is the backup.
///
/// Nothing here changes insulin. See `WhoopRecovery.percent(for:now:calendar:)` for why.
/// Every field is optional because a night can be missing any of them: the strap was off
/// the wrist, charging, or WHOOP had not finished writing when the app looked.
struct WhoopRecovery: Codable, Equatable {
    /// When the main sleep ended. This is the night the numbers describe.
    var night: Date
    /// When the app read them. Used for freshness, which `night` cannot give on its own:
    /// a reading taken three days late still describes the night it describes.
    var readAt: Date
    /// Beats per minute.
    var restingHeartRate: Double?
    /// Breaths per minute.
    var respiratoryRate: Double?
    /// A fraction, not a percentage: 0.96 means 96%.
    var oxygenSaturation: Double?
    /// Time actually asleep, not time in bed.
    var sleepHours: Double?
    /// WHOOP's Recovery score, 0 to 100. Only the Mac has this, HRV and skin temperature.
    var recoveryScore: Double?
    /// Milliseconds (RMSSD).
    var hrvMS: Double?
    var skinTempCelsius: Double?
    /// The middle value of Evan's earlier nights. Only the Mac has it.
    var usual: Usual?
    /// Where the numbers came from. Nil in a reading saved before the Mac was a source.
    var source: Source?
    /// Up to seven nights, oldest first, ending with this one. Only the Mac has it.
    var recent: [WhoopMacRecovery.Night]?
    /// The signals the Mac found off together, by its own names for them. Usually empty.
    var unlikeUsual: [String]?

    enum Source: String, Codable { case whoop, appleHealth }

    struct Usual: Codable, Equatable {
        var restingHeartRate: Double?
        var respiratoryRate: Double?
        var oxygenSaturation: Double?
        var sleepHours: Double?
        var recoveryScore: Double?
        var hrvMS: Double?
        var skinTempCelsius: Double?
    }

    // MARK: Plausibility

    /// Ranges outside which a value is treated as missing rather than believed.
    ///
    /// These are not clinical limits. They are wide enough that a real reading never
    /// trips them, and narrow enough to catch a unit mix-up or a garbage sample, which
    /// is the failure these guard against. A value outside its range is dropped, not
    /// clamped: a wrong number is worse than no number.
    static let plausibleRestingHeartRate = 30.0 ... 120.0
    static let plausibleRespiratoryRate = 6.0 ... 30.0
    static let plausibleOxygenSaturation = 0.70 ... 1.0
    static let plausibleSleepHours = 0.0 ... 16.0
    static let plausibleRecoveryScore = 0.0 ... 100.0
    static let plausibleHRV = 1.0 ... 500.0
    static let plausibleSkinTemp = 20.0 ... 45.0

    /// Returns the value if it is plausible, else nil. Call this on every reading before storing it.
    static func plausible(_ value: Double?, in range: ClosedRange<Double>) -> Double? {
        guard let value, value.isFinite, range.contains(value) else { return nil }
        return value
    }

    /// The same reading with every implausible field dropped.
    var checked: WhoopRecovery {
        var copy = self
        copy.restingHeartRate = Self.plausible(restingHeartRate, in: Self.plausibleRestingHeartRate)
        copy.respiratoryRate = Self.plausible(respiratoryRate, in: Self.plausibleRespiratoryRate)
        copy.oxygenSaturation = Self.plausible(oxygenSaturation, in: Self.plausibleOxygenSaturation)
        copy.sleepHours = Self.plausible(sleepHours, in: Self.plausibleSleepHours)
        copy.recoveryScore = Self.plausible(recoveryScore, in: Self.plausibleRecoveryScore)
        copy.hrvMS = Self.plausible(hrvMS, in: Self.plausibleHRV)
        copy.skinTempCelsius = Self.plausible(skinTempCelsius, in: Self.plausibleSkinTemp)
        return copy
    }

    /// Whether anything at all survived the plausibility check.
    var hasAnyValue: Bool {
        [restingHeartRate, respiratoryRate, oxygenSaturation, sleepHours, recoveryScore, hrvMS, skinTempCelsius]
            .contains { $0 != nil }
    }

    /// "19 below usual", at the precision the value is shown with, or nil without both numbers.
    static func comparison(_ value: Double?, usual: Double?, digits: Int = 0) -> String? {
        guard let value, let usual else { return nil }
        let scale = pow(10.0, Double(digits))
        let difference = ((value * scale).rounded() - (usual * scale).rounded()) / scale
        guard difference != 0 else { return "Same as usual" }
        return String(format: "%.\(digits)f", abs(difference)) + (difference < 0 ? " below usual" : " above usual")
    }

    // MARK: The morning card

    /// How far the score has to be from usual, in points, to be worth calling different.
    static let usualBand = 10.0

    /// How the score compares, in plain words, or nil without a score.
    var summary: String? {
        guard let recoveryScore else { return nil }
        guard let usual = usual?.recoveryScore else { return "Not enough nights yet to know your usual." }
        if abs(recoveryScore - usual) < Self.usualBand { return "About your usual." }
        return recoveryScore < usual ? "Lower than your usual." : "Higher than your usual."
    }

    /// The supporting numbers on one line, leaving out any that are missing. Nil when all are.
    var atAGlance: String? {
        let parts = [
            hrvMS.map { "HRV \(Int($0.rounded()))" },
            restingHeartRate.map { "Resting HR \(Int($0.rounded()))" },
            sleepHours.map { String(format: "Slept %.1f h", $0) }
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// What is off this morning, when several signals are off together, or nil. For information
    /// only: it names no illness and changes no insulin.
    var unusualNote: String? {
        unusualSignals.map { "\($0) A hard day, poor sleep, alcohol or getting sick can all do this." }
    }

    /// The same notice without the explanation, for the short page on Home.
    var unusualSignals: String? {
        let words = [
            "restingHeartRate": "resting heart rate is up",
            "hrvMs": "HRV is down",
            "skinTempC": "skin temperature is up",
            "respiratoryRate": "breathing is faster"
        ]
        let off = (unlikeUsual ?? []).compactMap { words[$0] }
        guard !off.isEmpty else { return nil }
        return "Not like your usual: \(off.joined(separator: ", "))."
    }

    // MARK: Main sleep

    /// Longest gap between asleep spans that still counts as one night.
    static let longestWakeInNight: TimeInterval = 3 * 3600

    /// The longest sleep that ended today, or nil when none has.
    ///
    /// Spans are merged first, so two records of the same hour count once. Only sleep that
    /// ended today counts: returning an older night would mark today as read and stop the
    /// app looking again once the real night syncs.
    static func mainSleep(
        from spans: [DateInterval],
        now: Date,
        calendar: Calendar = .current
    ) -> (start: Date, end: Date, hours: Double)? {
        var nights: [(start: Date, end: Date, asleep: TimeInterval)] = []
        for span in spans.sorted(by: { $0.start < $1.start }) {
            if let last = nights.last, span.start.timeIntervalSince(last.end) <= longestWakeInNight {
                let added = max(0, span.end.timeIntervalSince(max(span.start, last.end)))
                nights[nights.count - 1].asleep += added
                nights[nights.count - 1].end = max(last.end, span.end)
            } else {
                nights.append((span.start, span.end, span.duration))
            }
        }
        return nights
            .filter { calendar.isDate($0.end, inSameDayAs: now) }
            .max { $0.asleep < $1.asleep }
            .map { ($0.start, $0.end, $0.asleep / 3600) }
    }

    // MARK: Freshness

    /// The hour by which this morning's reading must exist. Past it, with nothing fresh,
    /// insulin is left alone rather than carried over from an older night.
    static let deadlineHour = 12

    /// Whether this reading describes the night that just ended and was read today.
    ///
    /// Both halves are needed. A reading from this morning that describes a night three
    /// days ago is stale data WHOOP wrote late; a reading of last night taken a week later
    /// is a stale read. Either way it says nothing about today.
    func isFresh(now: Date, calendar: Calendar = .current) -> Bool {
        guard readAt <= now else { return false } // a reading from the future is a clock fault
        return calendar.isDate(readAt, inSameDayAs: now) && calendar.isDate(night, inSameDayAs: now)
    }

    /// Plain words for why a reading is not being used, or nil when it is fresh and usable.
    ///
    /// `nil` recovery before the deadline is "not read yet", which is normal at 6am and not
    /// a fault. After the deadline it is a miss, and the app says so.
    static func staleReason(for recovery: WhoopRecovery?, now: Date, calendar: Calendar = .current) -> String? {
        let pastDeadline = calendar.component(.hour, from: now) >= deadlineHour
        // Yesterday's reading is still saved each morning, and means only that today's is not in yet.
        guard let recovery, recovery.isFresh(now: now, calendar: calendar) else {
            return pastDeadline
                ? "No recovery from last night yet."
                : "Last night's recovery has not been read yet."
        }
        guard recovery.checked.hasAnyValue else {
            return "Last night's recovery came back with nothing usable in it."
        }
        return nil
    }

    // MARK: Dosing

    /// 100 means insulin is unchanged.
    static let neutralPercent = 100

    /// Whether a recovery-driven change to insulin has been approved. It has not.
    ///
    /// Two reasons it is still false. Evan has not approved a direction, size or cap, which
    /// is a dosing number and his call. And mark-e's own W4 report measured recovery making
    /// glucose prediction *worse* over 140 days, 26.2 against 24.5 mean absolute error, so
    /// there is no evidence yet that a factor in either direction would help.
    ///
    /// Flipping this to true is not enough to ship a factor: `percent` has no curve to apply.
    /// Both have to change together, with tests, after Evan approves the numbers.
    static let approvedForDosing = false

    /// What recovery does to insulin: nothing, always, for every input.
    ///
    /// The arguments are real and the freshness rules above are live, so the display and the
    /// fail-safes can be tested now and the curve dropped in later without rewiring anything.
    static func percent(
        for recovery: WhoopRecovery?,
        now: Date,
        calendar: Calendar = .current
    ) -> Int {
        guard approvedForDosing else { return neutralPercent }
        guard let recovery, recovery.isFresh(now: now, calendar: calendar), recovery.checked.hasAnyValue else {
            return neutralPercent
        }
        // No approved curve. Reaching here means `approvedForDosing` was flipped without one.
        return neutralPercent
    }
}

// MARK: - The Mac mini

/// What West's `/api/health/recovery` page on the Mac sends: the latest night WHOOP knows about,
/// which is not always last night.
struct WhoopMacRecovery: Decodable, Equatable {
    struct Values: Decodable, Equatable {
        let recoveryScore: Double?
        let hrvMs: Double?
        let restingHeartRate: Double?
        let respiratoryRate: Double?
        let oxygenPercent: Double?
        let skinTempC: Double?
        let sleepHours: Double?
    }

    struct Night: Codable, Equatable {
        let night: Date
        let recoveryScore: Double?
    }

    let night: Date
    let scoreState: String
    let values: Values
    let normal: Values
    // Optional, so a Mac running an older page still works.
    var recent: [Night]?
    var unlikeUsual: [String]?
}

/// What happened when the Mac or private WHOOP relay was asked for last night.
enum WhoopMacAnswer: Equatable {
    case notSetUp
    /// No reply at all from the Mac mini.
    case unreachable
    /// A reply from the Mac mini, but not a recovery: its own WHOOP sign-in or connection failed.
    case failed
    /// Relay or upstream WHOOP rate-limited / temporarily backed off until `retryAt`.
    case rateLimited(retryAt: Date, message: String)
    /// Relay rejected the relay key (403) or needs WHOOP OAuth sign-in again (401).
    case relayAuthRequired(String)
    /// Relay is unreachable, unconfigured, or returned no data yet.
    case relayUnavailable(String)
    case night(WhoopMacRecovery)

    /// The page to ask, from what was typed in, or nil unless it is a plain https address.
    static func url(from typed: String) -> URL? {
        let typed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.contains(where: \.isWhitespace),
              var parts = URLComponents(string: typed.contains("://") ? typed : "https://" + typed),
              parts.scheme == "https", parts.host?.contains(".") == true
        else { return nil }
        parts.path = "/api/health/recovery"
        return parts.url
    }

    /// WHOOP's reading of the night that ended today, or nil when it is older or not scored.
    func reading(now: Date, calendar: Calendar = .current) -> WhoopRecovery? {
        guard case let .night(mac) = self, mac.scoreState == "SCORED" else { return nil }
        let reading = WhoopRecovery(
            night: mac.night,
            readAt: now,
            restingHeartRate: mac.values.restingHeartRate,
            respiratoryRate: mac.values.respiratoryRate,
            oxygenSaturation: mac.values.oxygenPercent.map { $0 / 100 },
            sleepHours: mac.values.sleepHours,
            recoveryScore: mac.values.recoveryScore,
            hrvMS: mac.values.hrvMs,
            skinTempCelsius: mac.values.skinTempC,
            usual: .init(
                restingHeartRate: mac.normal.restingHeartRate,
                respiratoryRate: mac.normal.respiratoryRate,
                oxygenSaturation: mac.normal.oxygenPercent.map { $0 / 100 },
                sleepHours: mac.normal.sleepHours,
                recoveryScore: mac.normal.recoveryScore,
                hrvMS: mac.normal.hrvMs,
                skinTempCelsius: mac.normal.skinTempC
            ),
            source: .whoop,
            recent: mac.recent,
            unlikeUsual: mac.unlikeUsual
        ).checked
        return reading.isFresh(now: now, calendar: calendar) && reading.hasAnyValue ? reading : nil
    }

    /// Whether asking again today is pointless.
    func isFinal(now: Date, calendar: Calendar = .current) -> Bool {
        switch self {
        case .notSetUp: return true
        case .failed,
             .rateLimited,
             .relayAuthRequired,
             .relayUnavailable,
             .unreachable: return false
        case let .night(mac):
            return calendar.isDate(mac.night, inSameDayAs: now) && ["SCORED", "UNSCORABLE"].contains(mac.scoreState)
        }
    }

    /// Plain words for why WHOOP's own numbers are not on screen, or nil when they are.
    func note(now: Date, calendar: Calendar = .current) -> String? {
        switch self {
        case .notSetUp:
            return "Connect your private WHOOP relay or add your Mac mini's address in Settings → WHOOP → Recovery and sleep to see your WHOOP Recovery score and HRV."
        case .unreachable:
            return "Could not reach the Mac mini. Check that Tailscale is on."
        case .failed:
            return "The Mac mini answered but could not get your WHOOP data."
        case let .rateLimited(retryAt, message):
            let formattedTime = retryAt.formatted(date: .omitted, time: .shortened)
            let base = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if base.isEmpty {
                return "WHOOP rate limit reached. Try again after \(formattedTime)."
            }
            return "\(base) Try again after \(formattedTime)."
        case let .relayAuthRequired(message),
             let .relayUnavailable(message):
            return message
        case let .night(mac):
            guard calendar.isDate(mac.night, inSameDayAs: now) else {
                return "WHOOP has not finished last night yet."
            }
            switch mac.scoreState {
            case "SCORED": return nil
            case "UNSCORABLE": return "WHOOP could not score last night."
            default: return "WHOOP is still scoring last night."
            }
        }
    }
}
