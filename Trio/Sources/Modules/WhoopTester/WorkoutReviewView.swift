import SwiftUI
import UniformTypeIdentifiers

struct WorkoutReviewView: View {
    typealias Session = WorkoutReview.Session
    let service: WhoopService
    @State private var selecting = false
    @State private var csvError = false
    @ObservedObject private var feed = ReviewFeed.shared
    @AppStorage("review.auto") private var auto = false
    @AppStorage("review.health") private var health = false
    @AppStorage("review.audit") private var audit = true
    @AppStorage("review.classify") private var classify = false
    @AppStorage("review.analysis") private var insights = false
    @AppStorage("review.matches") private var choices = Data()
    @State private var pulses = [WorkoutReview.Pulse]()
    @State private var outcomes = [WorkoutReview.Outcome]()
    @State private var message = ""
    @State private var group = "Isolated"
    @State private var clock = "All"
    @State private var food = "All"
    @State private var insulin = "All"
    @State private var start = "All"

    private var overrides: [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: choices)) ?? [:]
    }

    private var local: [Session] {
        service.sessionLedger.sessions.compactMap { row in
            guard let start = row.detectedStart, let end = row.detectedEnd, end > start,
                  start >= Date() - 90 * 86400 else { return nil }
            return Session(
                id: row.localID.uuidString,
                start: start,
                end: end,
                name: row.userLabel?.rawValue ?? row.detectedLabel?.rawValue ?? "Unlabeled"
            )
        }.sorted { $0.start > $1.start }
    }

    private func correct(_ id: String, _ choice: String?) {
        var copy = overrides
        if let choice, choice != "-" { copy = copy.filter { $0.value != choice } }
        copy[id] = choice
        choices = (try? JSONEncoder().encode(copy)) ?? choices
    }

    var body: some View {
        let detections = local
        let original = WorkoutReview.matches(detections, feed.sessions, overrides: [:])
        let reviewed = choices.isEmpty ? original : WorkoutReview.matches(detections, feed.sessions, overrides: overrides)
        List {
            Section("Past 90 days") {
                Text(feed.status)
                if let strain = feed.cycleStrain, let cycleStart = feed.cycleStart {
                    LabeledContent("WHOOP Strain", value: String(format: "%.1f / 21", strain))
                    Text("Cycle began " + cycleStart.formatted()).font(.caption)
                }
                if let checked = feed.checked { Text("Last read \(checked.formatted())").font(.caption) }
                Button(feed.busy ? "Checking…" : "Refresh workouts") {
                    Task {
                        await feed.refresh(force: true)
                        if WhoopRelayAccess.enabled { await service.readRecovery(force: true) }
                    }
                }
                .disabled(feed.busy)
                Button("Review workouts.csv privately") { selecting = true }.disabled(feed.busy)
                if csvError { Text("Could not read workouts.csv. Choose a WHOOP workout export.") }
                Toggle("Automatic sync", isOn: $auto)
                    .onChange(of: auto) { _, value in if value { Task { await feed.refresh() } } }
                Toggle("Apple Health backup", isOn: $health)
                    .onChange(of: health) { _, value in
                        Task { if value { await feed.allowHealth() } else { await feed.refresh() } }
                    }
                Text(
                    "Uses your private relay when connected, otherwise the optional Mac. Health and imported CSV are backups. Sync checks every 15 minutes while the app can run."
                )
                .font(.caption)
            }
            WhoopRelaySettingsSection(service: service)
            Section("Review only") {
                Toggle("Workout accuracy", isOn: $audit)
                Toggle("Activity estimates", isOn: $classify)
                Toggle("Glucose insights", isOn: $insights)
                Text("Corrections here never change insulin or the workout learner.").font(.caption)
            }
            if audit { accuracy(original, reviewed) }
            if classify { recognition(original) }
            if insights { glucoseSection }
            if audit || classify {
                Section("Detected workouts") {
                    ForEach(reviewed) { row in
                        DisclosureGroup {
                            Text("Duration: \(Int(row.local.end.timeIntervalSince(row.local.start) / 60)) min")
                            Text("Saved answer: \(row.local.name). This is not an automatic estimate.")
                            if classify {
                                let guess = WorkoutReview.guess(row.local, pulses: pulses)
                                Text("Estimate: \(guess.label) · \(guess.detail)")
                            }
                            if let ref = row.reference {
                                Text("Start \(minutes(row.local.start, ref.start)) · End \(minutes(row.local.end, ref.end))")
                            }
                            if audit {
                                Menu("Correct match") {
                                    Button("Use automatic match") { correct(row.id, nil) }
                                    Button("No match") { correct(row.id, "-") }
                                    ForEach(
                                        feed.sessions
                                            .filter { abs($0.start.timeIntervalSince(row.local.start)) < 86400 }
                                    ) { item in
                                        Button("\(item.name) · \(item.start.formatted())") { correct(row.id, item.id) }
                                    }
                                }
                            }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(row.reference?.name ?? (row.ambiguous ? "Multiple possibilities" : "No match"))
                                Text(row.local.start.formatted() + (row.manual ? " · Corrected" : "")).font(.caption)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Workout review")
        .fileImporter(isPresented: $selecting, allowedContentTypes: [.commaSeparatedText]) { result in
            guard case let .success(url) = result else { return }
            Task {
                let loaded = await feed.preview(url)
                csvError = !loaded
            }
        }
        .task {
            let url = service.log.url
            pulses = await Task.detached { WorkoutReview.Pulse.read((try? String(contentsOf: url, encoding: .utf8)) ?? "") }
                .value
            if auto { await feed.refresh() } else if feed.checked == nil { await feed.localOnly() }
        }
        .task(id: insights ? feed.checked : nil) {
            outcomes = []
            guard insights, !feed.sessions.isEmpty else { return }
            message = "Checking CGM coverage…"
            do {
                let history = try await ReviewHistory.load()
                let sessions = feed.sessions
                let rows = await Task.detached { WorkoutReview.outcomes(sessions, history: history) }.value
                guard !Task.isCancelled else { return }
                outcomes = rows
                message = rows.isEmpty ? "No complete CGM windows for these workouts." : ""
            } catch { message = "Could not read local glucose history." }
        }
    }

    private func minutes(_ actual: Date, _ reference: Date) -> String {
        String(format: "%+.1f min", actual.timeIntervalSince(reference) / 60)
    }

    @ViewBuilder private func accuracy(_ original: [WorkoutReview.Match], _ reviewed: [WorkoutReview.Match]) -> some View {
        let matched = original.filter { $0.reference != nil }
        let accounted = Set(original.flatMap { $0.candidates.map(\.id) })
        let misses = feed.sessions.filter { !accounted.contains($0.id) }
        Section("Workout accuracy · before corrections") {
            LabeledContent("Reference workouts", value: "\(feed.sessions.count)")
            LabeledContent("One-to-one matches", value: "\(matched.count) of \(original.count) detections")
            LabeledContent("Ambiguous detections", value: "\(original.filter(\.ambiguous).count)")
            if !feed.sessions.isEmpty {
                LabeledContent("Reference match rate", value: "\(100 * matched.count / feed.sessions.count)%")
                LabeledContent("Pending scores", value: "\(feed.sessions.filter(\.pending).count)")
                LabeledContent("Unmatched detections", value: "\(original.filter { $0.candidates.isEmpty }.count)")
                LabeledContent("Reference only", value: "\(misses.count)")
                LabeledContent("Matches after review", value: "\(reviewed.compactMap(\.reference).count)")
            }
            if !matched.isEmpty {
                let starts = matched
                    .compactMap { row in row.reference.map { abs(row.local.start.timeIntervalSince($0.start)) / 60 } }
                let ends = matched.compactMap { row in row.reference.map { abs(row.local.end.timeIntervalSince($0.end)) / 60 } }
                Text(String(
                    format: "Median absolute error · start %.1f min · end %.1f min",
                    WorkoutReview.median(starts),
                    WorkoutReview.median(ends)
                ))
            }
            Text("Reference-only workouts can predate monitoring. They are possible misses, not confirmed errors.").font(.caption)
            DisclosureGroup("Review possible misses") {
                ForEach(misses) { item in
                    let gap = service.diagnostics.events
                        .contains { $0.kind == .disconnected && $0.date >= item.start && $0.date <= item.end }
                    let logged = pulses.contains { $0.time >= item.start && $0.time <= item.end }
                    Text(
                        item.name + " · " + item.start.formatted() + (gap ? " · Disconnect" : "") +
                            (logged ? "" : " · No HR log") + (item.pending ? " · Pending" : "")
                    )
                }
            }
        }
    }

    private func recognition(_ rows: [WorkoutReview.Match]) -> some View {
        let scored = rows.compactMap { row -> (String, String)? in
            guard let ref = row.reference, !ref.pending, ["Walk", "Cardio", "Mixed", "Lifting"].contains(ref.label) else {
                return nil
            }
            return (WorkoutReview.guess(row.local, pulses: pulses).label, ref.label)
        }
        let recent = scored.prefix(Int(ceil(Double(scored.count) * 0.3)))
        let baseline = Dictionary(grouping: scored.dropFirst(recent.count), by: { $0.1 }).max { $0.value.count < $1.value.count }?
            .key
        return Section("Activity estimates · experimental") {
            if scored.isEmpty { Text("No matched workouts with a supported reference label yet.") }
            else {
                Text(
                    "Latest 30% · \(recent.filter { $0.0 == $0.1 }.count)/\(recent.count) agree with reference · \(recent.filter { $0.0 == "Unknown" }.count) unknown"
                )
            }
            if let baseline { Text("Always guessing \(baseline) · \(recent.filter { $0.1 == baseline }.count)/\(recent.count)") }
            Text("Loop averages can hide short efforts. Confidence describes signal coverage, not a measured probability.")
                .font(.caption)
        }
    }

    private func selector(_ title: String, _ value: Binding<String>, _ options: [String]) -> some View {
        Picker(title, selection: value) { ForEach(options, id: \.self) { Text($0).tag($0) } }
    }

    private var glucoseSection: some View {
        let filtered = outcomes.filter { row in
            row.clustered == (group == "Clustered") &&
                (clock == "All" || row.morning == (clock == "AM")) &&
                (food == "All" || row.meal == (food == "Yes")) &&
                (insulin == "All" || row.bolus == (insulin == "Yes")) &&
                (start == "All" || row.baseline < 140 && start == "<140" || row.baseline >= 140 && start == "≥140")
        }
        return Section("Workout insights · mg/dL") {
            selector("Sessions", $group, ["Isolated", "Clustered"])
            selector("Start time", $clock, ["All", "AM", "PM"])
            selector("Starting glucose", $start, ["All", "<140", "≥140"])
            selector("Meal logged", $food, ["All", "Yes", "No"])
            selector("Bolus logged", $insulin, ["All", "Yes", "No"])
            Text(
                "From 2 hours before exercise through each window for meal and bolus logs. Changes are from workout start. Overnight starts at 10 PM or workout end if later, through 6 AM. Requires 75% CGM coverage. Associations only."
            )
            .font(.caption)
            if !message.isEmpty { Text(message) }
            if !outcomes.isEmpty && filtered.isEmpty { Text("No workouts match these filters.") }
            ForEach(Set(filtered.map(\.sport)).sorted(), id: \.self) { sport in
                DisclosureGroup(sport) {
                    ForEach(["During", "0–1 h", "1–3 h", "3–6 h", "Overnight"], id: \.self) { period in
                        let rows = filtered.filter { $0.sport == sport && $0.period == period }
                        Text(period + " · " + WorkoutReview.summary(rows)).font(.footnote)
                    }
                }
            }
        }
    }
}
