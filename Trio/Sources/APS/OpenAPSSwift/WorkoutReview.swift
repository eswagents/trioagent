import Foundation

/// A read-only projection. No references to the service, learner or pump.
enum WorkoutReview {
    struct Session: Identifiable {
        let id: String
        let start: Date
        let end: Date
        let name: String
        var pending = false
        var label: String {
            if name.lowercased().contains("mixed") { return "Mixed" }
            return WhoopActivityLabel(whoopSport: name).rawValue.capitalized
        }
    }

    struct Pulse {
        let time: Date
        let bpm: Double
        let hrv: Double?
        static func read(_ text: String) -> [Pulse] {
            let formatter = ISO8601DateFormatter()
            return text.split(whereSeparator: \.isNewline).compactMap { line -> Pulse? in
                let f = line.split(separator: ",", omittingEmptySubsequences: false)
                guard f.count >= 4, let t = formatter.date(from: String(f[0])),
                      let bpm = Double(f[1]), (25 ... 250).contains(bpm) else { return nil }
                return Pulse(time: t, bpm: bpm, hrv: Double(f[3]))
            }.sorted { $0.time < $1.time }
        }
    }

    struct Match: Identifiable {
        let local: Session
        let candidates: [Session]
        let reference: Session?
        let manual: Bool
        var id: String { local.id }
        var ambiguous: Bool { reference == nil && !manual && !candidates.isEmpty }
    }

    static func matches(_ local: [Session], _ sources: [Session], overrides: [String: String]) -> [Match] {
        let ids = Set(sources.map(\.id))
        let valid = overrides.filter { key, value in
            local.contains { $0.id == key } && (value == "-" || ids.contains(value))
        }
        let reserved = Set(valid.values)
        let options = local.map { item in
            sources.filter { ref in
                let duration = min(item.end.timeIntervalSince(item.start), ref.end.timeIntervalSince(ref.start))
                let overlap = min(item.end, ref.end).timeIntervalSince(max(item.start, ref.start))
                return duration > 0 && (
                    overlap >= WhoopSessionLedger.minimumOverlapSeconds ||
                        overlap / duration >= WhoopSessionLedger.minimumOverlapFraction
                )
            }
        }
        let owners = Dictionary(
            grouping: local.indices.filter { valid[local[$0].id] == nil }
                .flatMap { options[$0] },
            by: \.id
        )
        return local.indices.map { i in
            let choice = valid[local[i].id]
            let free = options[i].filter { !reserved.contains($0.id) }
            let auto = free.count == 1 && owners[free[0].id]?.count == 1 ? free[0] : nil
            let selected = choice.map { id in sources.first { $0.id == id } } ?? auto
            return Match(local: local[i], candidates: options[i], reference: selected, manual: choice != nil)
        }
    }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let v = values.sorted()
        return (v[(v.count - 1) / 2] + v[v.count / 2]) / 2
    }

    /// Fixed hypotheses on logged loop averages. Never read a user's answer as a prediction.
    struct Guess {
        let label: String
        let detail: String
    }

    static func guess(_ session: Session, pulses: [Pulse]) -> Guess {
        let samples = pulses.filter { $0.time >= session.start && $0.time <= session.end }
        let rates = samples.map(\.bpm)
        let gaps = zip(samples, samples.dropFirst()).map { $1.time.timeIntervalSince($0.time) }
        guard rates.count >= 4, let first = samples.first, let last = samples.last,
              first.time.timeIntervalSince(session.start) <= 420, session.end.timeIntervalSince(last.time) <= 420,
              (gaps.max() ?? 0) <= 600 else { return Guess(label: "Unknown", detail: "Sparse heart rate log") }
        let avg = rates.reduce(0, +) / Double(rates.count)
        let peak = rates.max() ?? 0
        let high = Double(rates.filter { $0 >= 135 }.count) / Double(rates.count)
        let swings = zip(rates, rates.dropFirst()).filter { abs($1 - $0) >= 18 }.count
        let variability = samples.compactMap(\.hrv).filter { $0.isFinite && $0 > 0 && $0 < 1000 }
        let hrv = variability.isEmpty ? "" : " · HRV \(Int(median(variability))) ms"
        let label: String
        if high >= 0.75 { label = "Cardio" }
        else if swings >= 3, high >= 0.4 { label = "Mixed" }
        else if swings >= 3, peak >= 125 { label = "Lifting" }
        else if avg >= 90, avg < 115, peak < 125, swings == 0 { label = "Walk" }
        else { label = "Unknown" }
        let quality = rates.count >= 8 && label != "Unknown" ? "Moderate" : "Low"
        return Guess(
            label: label,
            detail: "\(quality) confidence · \(Int(avg)) avg / \(Int(peak)) peak bpm · \(Int(high * 100))% ≥135 · \(swings) swings\(hrv)"
        )
    }

    struct History {
        var glucose: [(Date, Double)] = []
        var meals: [Date] = []
        var boluses: [Date] = []
    }

    struct Outcome {
        let sport: String
        let period: String
        let clustered: Bool
        let morning: Bool
        let meal: Bool
        let bolus: Bool
        let baseline: Double
        let delta: Double
        let minimum: Double
    }

    static func outcomes(_ sessions: [Session], history: History, calendar: Calendar = .current) -> [Outcome] {
        let glucose = history.glucose.filter { $0.1.isFinite && $0.1 > 0 }.sorted { $0.0 < $1.0 }
        var result = [Outcome]()
        for s in sessions where s.end > s.start {
            let day = calendar.startOfDay(for: s.end)
            guard let night = calendar.date(bySettingHour: 22, minute: 0, second: 0, of: day),
                  let wake = calendar.date(byAdding: .hour, value: 8, to: night) else { continue }
            let readings = glucose.filter { $0.0 >= s.start - 600 && $0.0 <= max(wake, s.end + 21600) }
            guard let start = readings.last(where: { $0.0 <= s.start })?.1 else { continue }
            let windows = [
                ("During", s.start, s.end),
                ("0–1 h", s.end, s.end + 3600),
                ("1–3 h", s.end + 3600, s.end + 10800),
                ("3–6 h", s.end + 10800, s.end + 21600),
                ("Overnight", max(night, s.end), wake)
            ]
            for (period, from, to) in windows {
                let duration = to.timeIntervalSince(from)
                guard duration >= 300 else { continue }
                let data = readings.filter { $0.0 >= from && $0.0 < to }
                let bins = Set(data.map { Int($0.0.timeIntervalSince(from) / 300) })
                guard Double(bins.count) >= 0.75 * ceil(duration / 300), let last = data.last,
                      to.timeIntervalSince(last.0) <= 600, let low = data.map(\.1).min() else { continue }
                let group = sessions.contains { $0.id != s.id && $0.end > s.start - 21600 && $0.start < max(to, s.end + 21600) }
                result.append(Outcome(
                    sport: s.label,
                    period: period,
                    clustered: group,
                    morning: calendar.component(.hour, from: s.start) < 12,
                    meal: history.meals.contains { $0 >= s.start - 7200 && $0 < to },
                    bolus: history.boluses.contains { $0 >= s.start - 7200 && $0 < to },
                    baseline: start,
                    delta: last.1 - start,
                    minimum: low
                ))
            }
        }
        return result
    }

    static func summary(_ rows: [Outcome]) -> String {
        guard rows.count >= 10 else { return "\(rows.count)/10 comparable workouts" }
        let changes = rows.map(\.delta)
        let lows = rows.filter { $0.minimum < 70 }.count
        return "n=\(rows.count) · median start \(Int(median(rows.map(\.baseline)))) · median change \(Int(median(changes))) (\(Int(changes.min()!)) to \(Int(changes.max()!))) · median low point \(Int(median(rows.map(\.minimum)))) · below 70 in \(lows)/\(rows.count)"
    }
}
