import Charts
import SwiftUI
import UniformTypeIdentifiers

/// The WHOOP screens. `home` opens from the badge on Home and holds only what Evan needs daily.
/// `menu` opens from Settings and leads to the detail pages.
enum WhoopPage {
    case home
    case menu
    case recovery
    case insulin
    case workouts
    case scores
    case connection

    static let details: [WhoopPage] = [.recovery, .insulin, .workouts, .scores, .connection]

    var title: String {
        switch self {
        case .home,
             .menu: return "WHOOP"
        case .recovery: return "Recovery and sleep"
        case .insulin: return "Insulin and learning"
        case .workouts: return "Workouts"
        case .scores: return "Scores and history"
        case .connection: return "Connection and Bluetooth"
        }
    }
}

struct WhoopTesterView: View {
    @ObservedObject var service: WhoopService
    let page: WhoopPage
    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppState.self) private var appState
    @AppStorage(WhoopRelayAccess.enabledKey) private var relayEnabled = false
    @State private var macAddress = ""
    @State private var macAddressRejected = false

    private var snapshot: WhoopConnectivitySnapshot {
        service.connectivity(at: max(Date(), service.freshnessTick))
    }

    var body: some View {
        Form { sections(snapshot) }
            .scrollContentBackground(.hidden)
            .background(appState.trioBackgroundColor(for: colorScheme))
            .navigationTitle(page.title)
            .navigationBarTitleDisplayMode(.automatic)
            .onAppear { service.refresh() }
            .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { _ in service.refresh() }
            .onDisappear { service.stopScan() }
    }

    @ViewBuilder private func sections(_ current: WhoopConnectivitySnapshot) -> some View {
        switch page {
        case .home:
            if service.questionAsked != nil { questionSection }
            if current.troubleshooting != .none { troubleshootingSection(current) }
            homeHeartRateSection(current)
            homeInsulinSection
            homeRecoverySection
        case .menu:
            if service.questionAsked != nil { questionSection }
            Section {
                ForEach(WhoopPage.details, id: \.self) { detail in
                    NavigationLink(detail.title) { WhoopTesterView(service: service, page: detail) }
                }
            }
            .listRowBackground(Color.chart)
        case .recovery:
            if service.recoveryNote == nil, service.recovery != nil { morningSection }
            recoverySection
            WhoopRelaySettingsSection(service: service)
        case .insulin:
            insulinSection
            learningSection
        case .workouts:
            Section {
                NavigationLink("Workout review") { WorkoutReviewView(service: service) }
            }
            .listRowBackground(Color.chart)
            recentSessionsSection
        case .scores:
            scoresSection
            WhoopHistorySection { workouts in
                let records = workouts.map { WhoopWorkoutRecord.fromCSV($0, firstSeenAt: Date()) }
                service.syncWorkouts(records)
            }
        case .connection:
            if current.troubleshooting != .none { troubleshootingSection(current) }
            connectionSection
            heartRateSection(current)
        }
    }

    private func homeHeartRateSection(_ current: WhoopConnectivitySnapshot) -> some View {
        Section {
            LabeledContent("Heart rate", value: current.liveHeartRate.map { "\($0) bpm" } ?? current.summary)
            if current.badge == .notPaired {
                Text("Set up in Settings → WHOOP → Connection and Bluetooth.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .listRowBackground(Color.chart)
    }

    /// Whether WHOOP is holding insulin back, until when, and how to undo it. The reasons and the
    /// before/with table are on the Insulin page. Every warning stays here.
    private var homeInsulinSection: some View {
        let percentLess = WhoopInsulinScale.highest - service.percentNow
        let cut = service.scale.flatMap { Date() < $0.fadeEnd && percentLess > 0 ? $0 : nil }
        return Section(footer: Text("Test only. Never dose from this screen.")) {
            if let running = service.running { runningRow(running) }
            if let cut {
                LabeledContent("Insulin") {
                    Text("\(percentLess)% less until ") + Text(cut.fadeEnd, style: .time)
                }
            }
            if service.running == nil, cut == nil { LabeledContent("Insulin", value: "Not changed by WHOOP") }
            gymButton
            insulinWarnings
        }
        .listRowBackground(Color.chart)
    }

    private var homeRecoverySection: some View {
        Section {
            if let note = service.recoveryNote {
                Text(note).foregroundStyle(.secondary)
            } else if let recovery = service.recovery {
                if let score = recovery.recoveryScore {
                    LabeledContent("Recovery", value: "\(Int(score.rounded()))%")
                }
                LabeledContent("Sleep", value: recovery.sleepHours.map { String(format: "%.1f h", $0) } ?? "Not recorded")
                if let unusual = recovery.unusualSignals {
                    Label(unusual, systemImage: "info.circle").font(.subheadline)
                }
            } else {
                LabeledContent("Recovery", value: "Not read yet")
            }
        }
        .listRowBackground(Color.chart)
    }

    /// Last night at a glance. Every number, and where it came from, is in the section below it.
    /// Shown, not acted on: see `WhoopRecovery.approvedForDosing`.
    private var morningSection: some View {
        Section(header: Text("This morning")) {
            if let recovery = service.recovery {
                VStack(alignment: .leading, spacing: 6) {
                    if let score = recovery.recoveryScore {
                        HStack(alignment: .firstTextBaseline) {
                            Text("Recovery \(Int(score.rounded()))%").font(.title2.bold())
                            Spacer()
                            if let comparison = WhoopRecovery.comparison(score, usual: recovery.usual?.recoveryScore) {
                                Text(comparison).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let glance = recovery.atAGlance { Text(glance).font(.subheadline) }
                    Text([recovery.summary, "This does not change your insulin."].compactMap { $0 }.joined(separator: " "))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if let recent = recovery.recent, recent.compactMap(\.recoveryScore).count > 1 {
                    WhoopRecoveryTrend(nights: recent, usual: recovery.usual?.recoveryScore)
                }
                if let unusual = recovery.unusualNote {
                    Label(unusual, systemImage: "info.circle").font(.subheadline)
                }
                if recovery.source != .whoop {
                    Text("From Apple Health, the backup. It has no Recovery score.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listRowBackground(Color.chart)
    }

    private var recoverySection: some View {
        Section(
            header: Text("Last night"),
            footer: Text(
                "WHOOP's own numbers come from your private WHOOP relay or optional Mac mini, with Apple Health as the backup. "
                    + "This changes nothing about insulin. "
                    + "A 140-day check of your own data made glucose predictions worse when recovery "
                    + "was added, so no adjustment is built until you decide one is worth it."
            )
        ) {
            if let note = service.recoveryNote {
                Text(note)
                    .font(.callout)
                    .foregroundStyle(Color.secondary)
                Button("Read from Apple Health") {
                    Task { await service.requestRecoveryAccess() }
                }
            } else if let recovery = service.recovery {
                recoveryRows(recovery)
            }
            if let note = service.macNote {
                Text(note)
                    .font(.callout)
                    .foregroundStyle(Color.secondary)
            }
            // Always offered: WHOOP can change a score after the first answer of the day.
            if relayEnabled || !service.macAddress.isEmpty {
                Button(relayEnabled ? "Refresh WHOOP Recovery" : "Ask the Mac mini again") {
                    Task { await service.readRecovery(force: true) }
                }
            }
            if !relayEnabled {
                macAddressField
            }
        }
        .listRowBackground(Color.chart)
    }

    @ViewBuilder private func recoveryRows(_ recovery: WhoopRecovery) -> some View {
        let usual = recovery.usual
        // Apple Health never has these three, so they are left out rather than shown as missing.
        if recovery.source == .whoop {
            recoveryRow("Recovery", recovery.recoveryScore, usual: usual?.recoveryScore, unit: "%")
            recoveryRow("Heart rate variability", recovery.hrvMS, usual: usual?.hrvMS, unit: " ms")
        }
        recoveryRow("Resting heart rate", recovery.restingHeartRate, usual: usual?.restingHeartRate, unit: " bpm")
        recoveryRow("Breaths per minute", recovery.respiratoryRate, usual: usual?.respiratoryRate, digits: 1)
        recoveryRow(
            "Blood oxygen",
            recovery.oxygenSaturation.map { $0 * 100 },
            usual: usual?.oxygenSaturation.map { $0 * 100 },
            unit: "%"
        )
        if recovery.source == .whoop {
            let fahrenheit = Locale.current.measurementSystem == .us
            let shown = { (celsius: Double) in fahrenheit ? celsius * 9 / 5 + 32 : celsius }
            recoveryRow(
                "Skin temperature",
                recovery.skinTempCelsius.map(shown),
                usual: usual?.skinTempCelsius.map(shown),
                digits: 1,
                unit: fahrenheit ? " °F" : " °C"
            )
        }
        recoveryRow("Asleep", recovery.sleepHours, usual: usual?.sleepHours, digits: 1, unit: " h")
        LabeledContent("From", value: recovery.source == .whoop ? "WHOOP" : "Apple Health backup")
        LabeledContent("Effect on insulin", value: "None")
    }

    /// A value and how it compares with the usual one, or plain words when there is no value.
    /// Never a zero standing in for nothing.
    private func recoveryRow(
        _ label: String,
        _ value: Double?,
        usual: Double?,
        digits: Int = 0,
        unit: String = ""
    ) -> some View {
        LabeledContent(label) {
            if let value {
                VStack(alignment: .trailing) {
                    Text(String(format: "%.\(digits)f", value) + unit)
                    if let comparison = WhoopRecovery.comparison(value, usual: usual, digits: digits) {
                        Text(comparison)
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    }
                }
            } else {
                Text("Not recorded").foregroundStyle(Color.secondary)
            }
        }
    }

    @ViewBuilder private var macAddressField: some View {
        LabeledContent("Mac mini address") {
            TextField("https://", text: $macAddress)
                .multilineTextAlignment(.trailing)
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .keyboardType(.URL)
        .submitLabel(.done)
        .onAppear { macAddress = service.macAddress }
        .onSubmit {
            macAddressRejected = !service.setMacAddress(macAddress)
            guard !macAddressRejected else { return }
            Task { await service.readRecovery(force: true) }
        }
        if macAddressRejected {
            Text("That is not an https address, so it was not saved.")
                .font(.callout)
                .foregroundStyle(Color.red)
        }
    }

    private var questionSection: some View {
        Section(
            header: Text("What are you doing?"),
            footer: Text(
                service
                    .insulinLock ??
                    "WHOOP Gym starts by itself on the fake pump. Lifting or Neither undoes it. Neither also rejects this session for post-workout learning."
            )
        ) {
            Text(
                "Your heart rate has been at or above \(Int(WhoopEffort.highHeartRate)) for \(WhoopEffort.minutesNeeded) minutes."
            )
            ForEach(WhoopAnswer.allCases) { answer in
                Button(answer.rawValue) { service.answer(answer) }.disabled(service.isBusy)
            }
        }
        .listRowBackground(Color.chart)
    }

    private func troubleshootingSection(_ current: WhoopConnectivitySnapshot) -> some View {
        let copy = service.isRetrying
            ? (
                title: "Reconnecting to your WHOOP",
                detail: "This takes up to \(Int(WhoopService.manualRetryLimit)) seconds. The result is in Settings → WHOOP → Connection and Bluetooth.",
                symbol: "arrow.triangle.2.circlepath.circle"
            )
            : troubleshootingCopy(current.troubleshooting)
        return Section(header: Text("Troubleshooting")) {
            VStack(alignment: .leading, spacing: 6) {
                Label(copy.title, systemImage: copy.symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(copy.detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if !service.isDemo, service.pairedName != nil, service.bluetoothAvailability == .poweredOn {
                Button(service.isRetrying ? "Retrying…" : "Retry connection") { service.retryConnection() }
                    .disabled(service.isRetrying)
            }
        }
        .listRowBackground(Color.chart)
    }

    private func troubleshootingCopy(
        _ kind: WhoopConnectivitySnapshot.TroubleshootingKind
    ) -> (title: String, detail: String, symbol: String) {
        switch kind {
        case .bluetoothOff:
            return (
                "Bluetooth is off",
                "Turn on Bluetooth in iPhone Settings so mark-e can reconnect to your WHOOP. This warning clears when readings resume.",
                "bolt.horizontal.circle"
            )
        case .bluetoothUnauthorized:
            return (
                "Bluetooth permission needed",
                "Allow Bluetooth for mark-e in iPhone Settings so it can read heart rate from your WHOOP.",
                "lock.shield"
            )
        case .lostConnection:
            return (
                "Strap link lost — reconnecting",
                "The Bluetooth connection dropped and mark-e is retrying automatically. Keep the strap nearby and confirm Heart Rate Broadcast is on in the WHOOP app.",
                "arrow.triangle.2.circlepath.circle"
            )
        case .delayedReadings:
            let detail: String
            switch service.ignoredMessage?.reason {
            case .offSkin:
                detail = "The strap says it is not touching your skin. Tighten it or move it slightly higher on your wrist."
            case .zero:
                detail =
                    "The strap is sending 0 bpm. In the WHOOP app, turn Heart Rate Broadcast off and on. If it stays at 0, restart the strap from its device settings."
            case .unreadable:
                detail =
                    "The strap is sending heart rate in a form mark-e cannot read. Send a screenshot of the Ignored message row in Settings → WHOOP → Connection and Bluetooth."
            case nil:
                detail =
                    "The strap is connected but sending no heart rate. In the WHOOP app, turn Heart Rate Broadcast off and on. If that does not help, restart the strap from its device settings."
            }
            return (
                "Strap connected — heart rate delayed",
                detail + " This clears by itself when readings arrive.",
                "clock.badge.exclamationmark"
            )
        case .heartRateUpdatesUnavailable:
            return (
                "Strap connected — heart rate updates off",
                "Your strap is connected over Bluetooth, but heart rate updates are not active. Turn on Heart Rate Broadcast in the WHOOP app and tap Retry connection.",
                "exclamationmark.triangle"
            )
        case .none:
            return ("", "", "")
        }
    }

    private func heartRateSection(_ current: WhoopConnectivitySnapshot) -> some View {
        Section(
            header: Text("Heart rate & Bluetooth diagnostics"),
            footer: Text("\(service.status) Diagnostics stay on this phone.")
        ) {
            LabeledContent("Status", value: current.summary)
            LabeledContent("Now", value: current.liveHeartRate.map { "\($0) bpm" } ?? "No live reading")
            LabeledContent("Bluetooth", value: service.bluetoothAvailability.label)
            LabeledContent("Strap connection", value: service.strapConnection.label)
            LabeledContent("Heart rate updates", value: service.heartRateUpdates.label)
            LabeledContent("Last valid reading") {
                if let lastValid = current.lastValidReadingAt {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(lastValid, style: .time)
                        Text(WhoopConnectivity.elapsedDescription(current.secondsSinceLastValidReading))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("None yet").foregroundStyle(.secondary)
                }
            }
            if let ignored = service.ignoredMessage {
                LabeledContent("Ignored message", value: "\(ignored.reason.rawValue) · \(ignored.bytes)")
            }
            LabeledContent("Latest reconnect") {
                if let reconnect = service.lastReconnectResult {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(reconnect.message)
                            .multilineTextAlignment(.trailing)
                        Text(reconnect.date, style: .time)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("None yet").foregroundStyle(.secondary)
                }
            }
            LabeledContent("Bluetooth profile", value: service.profile)
            LabeledContent("Recorded link gaps", value: "\(service.diagnostics.gapCount)")
            if let latency = service.diagnostics.latestReconnectLatencySeconds {
                LabeledContent(
                    "Last reconnect to HR",
                    value: WhoopConnectivity.elapsedDescription(latency).replacingOccurrences(of: " ago", with: "")
                )
            }
            if let beats = service.diagnostics.lastObservedBeatIntervals {
                LabeledContent("Beat intervals (2A37)", value: beats ? "Present" : "Not sent")
            }
            if service.diagnostics.duplicateSubscriptionsPrevented > 0 {
                LabeledContent("Duplicate subscribes skipped", value: "\(service.diagnostics.duplicateSubscriptionsPrevented)")
            }
        }
        .listRowBackground(Color.chart)
    }

    private var insulinSection: some View {
        Section(
            header: Text("Fake pump insulin"),
            footer: Text(
                "Test only. Never dose from this screen. Trio also holds back small automatic boluses while a high target runs, unless you allow them in SMB settings."
            )
        ) {
            if let running = service.running {
                runningRow(running)
                if running.isWhoopGym { snapshots }
            } else {
                LabeledContent("Temp target", value: "None")
            }
            gymButton
            if let scale = service.scale, Date() < scale.fadeEnd {
                LabeledContent("Experimental profile scale") {
                    Text("\(service.percentNow)% requested until ") + Text(scale.fadeEnd, style: .time)
                }
                Text(scale.reason).font(.footnote).foregroundStyle(.secondary)
            }
            if let answer = service.lastAnswer { LabeledContent("Last answer", value: answer) }
            insulinWarnings
        }
        .listRowBackground(Color.chart)
    }

    private func runningRow(_ running: WhoopGymTarget.Running) -> some View {
        LabeledContent(running.isEarlyGym ? "\(running.name), before the session" : running.name) {
            Text("\(running.target.formatted()) mg/dL until ") + Text(running.end, style: .time)
        }
    }

    @ViewBuilder private var gymButton: some View {
        if let running = service.running {
            if running.isWhoopGym {
                Button("Cancel WHOOP Gym", role: .destructive) { service.cancelGym() }.disabled(service.isBusy)
            }
        } else {
            // A cut that only reacts to a finished workout cannot take back insulin already given.
            Button("Gym in about an hour") { service.startEarlyGym() }.disabled(service.isBusy)
        }
    }

    @ViewBuilder private var insulinWarnings: some View {
        if let blocked = service.algorithmLock { Text(blocked).foregroundStyle(.orange) }
        if let note = service.note { Text(note).foregroundStyle(.orange) }
        if let lock = service.insulinLock, lock != service.note { Text(lock).font(.footnote).foregroundStyle(.secondary) }
    }

    @ViewBuilder private var snapshots: some View {
        if let after = service.after {
            Grid(alignment: .trailing, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    Text("Trio wanted").gridColumnAlignment(.leading)
                    Text("Before")
                    Text("With Gym")
                }
                .font(.footnote.bold())
                row("Glucose", \.glucose, "%.0f")
                row("Target", \.target, "%.0f")
                row("Insulin needed (U)", \.insulinRequested, "%.2f")
                row("Basal (U/hr)", \.basalRate, "%.2f")
                row("Small bolus (U)", \.smallBolus, "%.2f")
            }
            .font(.subheadline.monospacedDigit())
            Text(
                "Before \(service.before.map { time($0.date) } ?? "unknown"), with Gym \(time(after.date)). If glucose differs, part of the change comes from that."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
        } else {
            Text("Waiting for Trio's next calculation.").foregroundStyle(.secondary)
        }
    }

    private func row(_ title: String, _ value: KeyPath<WhoopInsulinSnapshot, Double>, _ format: String) -> some View {
        row(title, service.before?[keyPath: value], service.after?[keyPath: value], format)
    }

    private func row(_ title: String, _ value: KeyPath<WhoopInsulinSnapshot, Double?>, _ format: String) -> some View {
        row(title, service.before?[keyPath: value], service.after?[keyPath: value], format)
    }

    private func row(_ title: String, _ before: Double?, _ after: Double?, _ format: String) -> some View {
        GridRow {
            Text(title)
            Text(before.map { String(format: format, $0) } ?? "–")
            Text(after.map { String(format: format, $0) } ?? "–")
        }
        .accessibilityElement(children: .combine)
    }

    private func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    private var learningSection: some View {
        let learned = service.learner.summary(sessions: service.sessionLedger.sessions)
        return Section(
            header: Text("Learning"),
            footer: Text(
                "After each workout the app works out how much less insulin would have held you at 80, and sets the cut to what your last \(WhoopLearner.remembered) workouts needed. Between 0 and \(WhoopLearner.maxCut)%. It never adds insulin. All workouts share this one cut. A back-to-back session within \(Int(WhoopCutPolicy.clusterWindow / 3600)) hours gets all of it, and a workout on its own gets half. A walk on its own gets none and teaches nothing. Dismissed sessions teach nothing either. Swipe a change away to undo it."
            )
        ) {
            LabeledContent("Cut after a workout", value: "\(service.learner.cut)%")
            if learned.workouts > 0 {
                LabeledContent("Learned from", value: workoutCount(learned.workouts))
                Text(learned.confidence).font(.subheadline).foregroundStyle(.secondary)
            }
            if let note = service.learningNote {
                Text(note).font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(learned.kinds) { kind in
                LabeledContent(sessionLabel(kind.label)) {
                    VStack(alignment: .trailing) {
                        Text(workoutCount(kind.workouts))
                        if let low = kind.wentLow {
                            Text("\(low) went under \(Int(WhoopLearner.floor))").font(.caption)
                        }
                    }
                }
            }
            ForEach(service.learner.lessons.prefix(10)) { lesson in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(lesson.date, style: .date).font(.subheadline)
                        Spacer()
                        Text("\(lesson.cutBefore)% → \(lesson.cutAfter)%")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(lesson.cutBefore == lesson.cutAfter ? .secondary : .primary)
                    }
                    Text(lesson.reason).font(.footnote).foregroundStyle(.secondary)
                }
                .swipeActions {
                    if lesson == service.learner.lessons.first, lesson.cutBefore != lesson.cutAfter {
                        Button("Undo") { service.undo(lesson) }
                    }
                }
            }
            if service.learner.lessons.isEmpty {
                Text(
                    "Nothing learned yet. The first lesson comes \(Int(WhoopInsulinScale.observationHours)) hours after a workout."
                )
                .foregroundStyle(.secondary)
            }
        }
        .listRowBackground(Color.chart)
    }

    private func workoutCount(_ count: Int) -> String { count == 1 ? "1 workout" : "\(count) workouts" }

    private var recentSessionsSection: some View {
        let recent = Array(service.sessionLedger.sessions.sorted {
            ($0.effectiveStart ?? .distantPast) > ($1.effectiveStart ?? .distantPast)
        }.prefix(5))
        return Group {
            if !recent.isEmpty {
                Section(
                    header: Text("Recent sessions"),
                    footer: Text(
                        "Your corrections always win over later WHOOP edits or syncs. Dismissed detections never count as training examples."
                    )
                ) {
                    ForEach(recent) { session in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(sessionLabel(session.resolvedLabel))
                                        .font(.subheadline.weight(.medium))
                                    if let start = session.effectiveStart {
                                        Text(start.formatted(date: .abbreviated, time: .shortened))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    if let sport = session.whoopSport, !sport.isEmpty {
                                        Text("WHOOP: \(sport)\(session.whoopDeleted ? " (removed)" : "")")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Menu("Correct") {
                                    Button("Cardio") { service.correctSession(localID: session.localID, label: .cardio) }
                                    Button("Lifting") { service.correctSession(localID: session.localID, label: .lifting) }
                                    Button("Walk") { service.correctSession(localID: session.localID, label: .walk) }
                                    Button("Dismiss", role: .destructive) {
                                        service.correctSession(localID: session.localID, label: .dismissed) }
                                }
                                .font(.footnote)
                            }
                            if session.matchState == .ambiguous, !session.candidateWhoopIDs.isEmpty {
                                Text("Overlaps multiple WHOOP workouts — pick one if needed:")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                ForEach(session.candidateWhoopIDs, id: \.self) { candidateID in
                                    if let candidate = service.sessionLedger.workoutsByID[candidateID] {
                                        Button(
                                            "Match: \(candidate.sport) (\(candidate.start.formatted(date: .omitted, time: .shortened)))"
                                        ) {
                                            service.bindSession(localID: session.localID, to: candidateID)
                                        }
                                        .font(.caption)
                                    }
                                }
                            }
                        }
                    }
                }
                .listRowBackground(Color.chart)
            }
        }
    }

    private func sessionLabel(_ label: WhoopActivityLabel) -> String {
        switch label {
        case .cardio: return "Cardio"
        case .lifting: return "Lifting"
        case .walk: return "Walk"
        case .other: return "Other"
        case .unknown: return "Unlabeled"
        case .dismissed: return "Dismissed"
        }
    }

    private var scoresSection: some View {
        Section(
            header: Text("Scores"),
            footer: Text(
                "Worked out here from your heart rate with published formulas. They are not WHOOP's scores and never change insulin."
            )
        ) {
            LabeledContent("Max heart rate") {
                TextField("Not set", value: Binding(
                    get: { service.maxHeartRate == 0 ? nil : service.maxHeartRate },
                    set: { service.maxHeartRate = $0.map { min(max($0, 100), 230) } ?? 0 }
                ), format: .number)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
            }
            LabeledContent("Load today", value: service.maxHeartRate == 0 ? "Enter max heart rate" : "\(service.loadToday)")
            LabeledContent("Live HRV (RMSSD)", value: hrvText)
            if FileManager.default.fileExists(atPath: service.log.url.path) {
                ShareLink("Export heart rate log", item: service.log.url)
            }
        }
        .listRowBackground(Color.chart)
    }

    private var hrvText: String {
        guard service.connectivity().isFresh else { return "No fresh data" }
        if let hrv = service.hrv { return "\(Int(hrv.rounded())) ms" }
        if service.sendsBeatTiming { return "Collecting" }
        return service.heartRate == nil ? "No data" : "No beat intervals"
    }

    private var connectionSection: some View {
        Section(
            header: Text("Connection"),
            footer: Text(
                "In the WHOOP app, turn on Heart Rate Broadcast, then find and tap your WHOOP here. The app only ever connects to the one you pick."
            )
        ) {
            if let name = service.pairedName {
                LabeledContent("Paired", value: name)
                Button("Forget this WHOOP", role: .destructive) { service.forget() }
            }
            Button(service.isScanning ? "Stop looking" : "Find my WHOOP") {
                if service.isScanning { service.stopScan() } else { service.scan() }
            }
            if service.isScanning {
                ForEach(service.nearby) { device in
                    Button(device.name) { service.pair(device) }
                }
            }
            #if targetEnvironment(simulator)
                Button("Demo: start a made-up workout") { service.startDemo() }
                Button("Demo: lose the strap") { service.stopDemoBeats() }
            #endif
        }
        .listRowBackground(Color.chart)
    }
}

/// Compact WHOOP status badge under the pump on Home. Uses Trio's native pill styling, keeps
/// pending questions visible without hiding status, and opens WHOOP details in every state.
struct WhoopHomeButton: View {
    @ObservedObject var service: WhoopService
    let now: Date
    @State private var isPresented = false

    private var snapshot: WhoopConnectivitySnapshot {
        service.connectivity(at: max(now, service.freshnessTick))
    }

    private var accentColor: Color {
        switch snapshot.badge {
        case .live: return .red
        case .bluetoothUnauthorized,
             .hrDelayed,
             .reconnecting: return .orange
        case .bluetoothOff,
             .bluetoothUnsupported,
             .notPaired: return .secondary
        }
    }

    /// Whether WHOOP is holding insulin back right now, in a few words, or nil when it is not.
    /// Heart rate alone never said this, so the only way to tell was to open the screen.
    static func affectingInsulin(running: WhoopGymTarget.Running?, scale: WhoopInsulinScale?, now: Date) -> String? {
        if let running, running.isWhoopGym, now < running.end {
            return running.isEarlyGym ? "target, early" : "target"
        }
        if let cut = scale.map({ WhoopInsulinScale.highest - $0.percent(at: now) }), cut > 0 {
            return "\(cut)% less"
        }
        return nil
    }

    /// Kept out of the badge's own view builder: inlined, the two together took the type-checker
    /// past what it will do in reasonable time and the build failed.
    /// Lifted out of the badge's view builder. Seven cases of Text plus modifiers was already
    /// close to what the type-checker will do in reasonable time, and adding to it failed the
    /// build outright, so it stays in a function of its own.
    @ViewBuilder private func statusText(_ badge: WhoopConnectivitySnapshot.BadgeKind) -> some View {
        switch badge {
        case let .live(bpm):
            Text("WHOOP ·")
                .foregroundStyle(.secondary)
            Image(systemName: "heart.fill")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.red)
            Text("\(bpm)")
                .monospacedDigit()
                .foregroundStyle(.primary)
        case .hrDelayed:
            Text("WHOOP · HR delayed")
                .foregroundStyle(.orange)
        case .reconnecting:
            Text("WHOOP · Reconnecting")
                .foregroundStyle(.orange)
        case .bluetoothOff:
            Text("WHOOP · Bluetooth off")
                .foregroundStyle(.secondary)
        case .bluetoothUnauthorized:
            Text("WHOOP · Allow BT")
                .foregroundStyle(.orange)
        case .bluetoothUnsupported:
            Text("WHOOP · No BT")
                .foregroundStyle(.secondary)
        case .notPaired:
            Text("WHOOP · Pair")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func insulinChip(_ cutting: String?) -> some View {
        if let cutting {
            Text("·")
                .foregroundStyle(.secondary)
            Image(systemName: "arrow.down.right.circle.fill")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.blue)
            Text(cutting)
                .foregroundStyle(.primary)
        }
    }

    var body: some View {
        let current = snapshot
        let asking = service.questionAsked != nil
        let cutting = Self.affectingInsulin(running: service.running, scale: service.scale, now: now)
        Button { isPresented = true } label: {
            HStack(spacing: 4) {
                HStack(spacing: 4) {
                    statusText(current.badge)
                    insulinChip(cutting)
                }
                .font(.caption.weight(.semibold))
                .fontDesign(.rounded)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .glassMaterialFill(Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(accentColor.opacity(0.35), lineWidth: 1)
                )

                if asking {
                    Image(systemName: "questionmark.circle.fill")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("WHOOP")
        .accessibilityValue(
            current.summary
                + (cutting.map { ", holding insulin back, \($0)" } ?? "")
                + (asking ? ", question waiting" : "")
        )
        .accessibilityHint("Opens the short WHOOP page")
        .sheet(isPresented: $isPresented) {
            NavigationStack {
                WhoopTesterView(service: service, page: .home)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { isPresented = false } }
                    }
            }
        }
    }
}

/// The Settings row. Shows when a question is waiting.
struct WhoopSettingsRow: View {
    @ObservedObject var service: WhoopService

    var body: some View {
        // The switch sits here, in Settings, rather than inside the WHOOP screen, so its state
        // is visible without opening anything and it can be reached in one tap.
        Toggle(isOn: Binding(
            get: { service.adjustmentsEnabled },
            set: { service.adjustmentsEnabled = $0 }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Let WHOOP change insulin")
                Text(
                    service.adjustmentsEnabled
                        ? "After a workout, insulin is reduced for up to 3 hours."
                        : "Off. Insulin is never changed by WHOOP."
                )
                .font(.caption)
                .foregroundStyle(service.adjustmentsEnabled ? Color.secondary : Color.orange)
            }
        }
        .accessibilityHint("Turning this off returns insulin to normal straight away, even during a workout.")

        NavigationLink(destination: WhoopTesterView(service: service, page: .menu)) {
            LabeledContent("WHOOP") {
                if service.questionAsked != nil { Text("Question waiting").foregroundStyle(.orange) }
            }
        }
        .accessibilityLabel(service.questionAsked == nil ? "WHOOP" : "WHOOP, question waiting")
    }
}

/// Imported scores are for context only. No path to therapy settings or live measurements.
struct WhoopHistorySection: View {
    let store: WhoopHistoryStore
    let onWorkoutsImported: (([WhoopArchive.Workout]) -> Void)?
    @State private var archive = WhoopArchive()
    @State private var selecting = false
    @State private var confirmingRemoval = false
    @State private var busy = false
    @State private var hasStoredFile = false
    @State private var issue: String?

    init(
        store: WhoopHistoryStore = .defaultStore,
        onWorkoutsImported: (([WhoopArchive.Workout]) -> Void)? = nil
    ) {
        self.store = store
        self.onWorkoutsImported = onWorkoutsImported
    }

    var body: some View {
        Section {
            if let latest = archive.latest {
                LabeledContent("Latest cycle", value: latest.start.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("Recovery", value: display(latest.recovery, "%"))
                LabeledContent("WHOOP HRV", value: display(latest.hrv, " ms"))
                LabeledContent("Prior 28 cycles · median HRV", value: display(archive.medianHRV, " ms"))
                LabeledContent("Resting heart rate", value: display(latest.restingHR, " bpm"))
                LabeledContent("Sleep", value: display(latest.sleepMinutes, " min"))
                LabeledContent("Day strain", value: display(latest.strain, ""))
            }
            if !archive.workouts.isEmpty || !archive.cycles.isEmpty {
                Text("\(archive.cycles.count) cycles · \(archive.workouts.count) workouts")
                if let last = archive.workouts.first {
                    LabeledContent(last.sport, value: last.start.formatted(date: .abbreviated, time: .shortened))
                }
            }
            Button(busy ? "Reading history…" : "Import WHOOP CSV") { selecting = true }
                .disabled(busy)
            if hasStoredFile || !archive.cycles.isEmpty || !archive.workouts.isEmpty {
                Button("Remove imported history", role: .destructive) { confirmingRemoval = true }
                    .disabled(busy)
            }
            if let issue { Text(issue).font(.footnote).foregroundStyle(.secondary) }
        } header: {
            Text("Imported history")
        } footer: {
            Text(
                "Select physiological_cycles.csv or workouts.csv from your WHOOP export. Each file replaces its own history on this phone and stays excluded from backups. Historical scores never control insulin."
            )
        }
        .listRowBackground(Color.chart)
        .task { await reload() }
        .fileImporter(isPresented: $selecting, allowedContentTypes: [.commaSeparatedText]) { result in
            handleFileSelection(result)
        }
        .confirmationDialog("Remove imported WHOOP history?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button("Remove history", role: .destructive) { removeHistory() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "This deletes only the imported CSV history stored on this phone. Live readings and therapy settings stay unchanged."
            )
        }
    }

    private func reload() async {
        let store = store
        do {
            let loaded = try await Task.detached(priority: .utility) {
                (exists: store.fileExists(), archive: try store.load())
            }.value
            hasStoredFile = loaded.exists
            archive = loaded.archive
            issue = nil
        } catch {
            hasStoredFile = store.fileExists()
            issue = "Saved history could not be read. You can remove it or import a valid CSV."
        }
    }

    private func handleFileSelection(_ result: Result<URL, Error>) {
        switch result {
        case let .success(url):
            busy = true
            issue = nil
            let previous = archive
            let store = store
            Task { @MainActor in
                defer { busy = false }
                do {
                    let previousWorkouts = previous.workouts
                    let updated = try await Task.detached(priority: .userInitiated) {
                        try store.importCSV(from: url, into: previous)
                    }.value
                    archive = updated
                    hasStoredFile = store.fileExists()
                    if updated.workouts != previousWorkouts, !updated.workouts.isEmpty {
                        onWorkoutsImported?(updated.workouts)
                    }
                } catch {
                    hasStoredFile = store.fileExists()
                    issue = WhoopHistoryStore.importErrorMessage(for: error)
                }
            }
        case let .failure(error):
            if let message = WhoopHistoryStore.pickerErrorMessage(for: error) {
                issue = message
            }
        }
    }

    private func removeHistory() {
        busy = true
        issue = nil
        let store = store
        Task { @MainActor in
            defer { busy = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try store.remove()
                }.value
                archive = WhoopArchive()
                hasStoredFile = false
            } catch {
                hasStoredFile = store.fileExists()
                issue = "Could not remove saved history."
            }
        }
    }

    private func display(_ value: Double?, _ unit: String) -> String {
        guard let value else { return "Unavailable" }
        return value.formatted(.number.precision(.fractionLength(0 ... 1))) + unit
    }
}

/// Recovery over the last week, this morning emphasised, with the usual score as a dashed line.
private struct WhoopRecoveryTrend: View {
    let nights: [WhoopMacRecovery.Night]
    let usual: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Chart {
                if let usual {
                    RuleMark(y: .value("Usual", usual))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .foregroundStyle(.secondary)
                }
                ForEach(nights, id: \.night) { night in
                    if let score = night.recoveryScore {
                        BarMark(
                            x: .value("Night", night.night, unit: .day),
                            y: .value("Recovery", score),
                            width: .fixed(18),
                            stacking: .unstacked
                        )
                        .cornerRadius(4)
                        .foregroundStyle(Color.accentColor.opacity(night.night == nights.last?.night ? 1 : 0.4))
                        // Every bar is labelled because a touch screen has no hover to read a value with.
                        .annotation(position: .top, spacing: 2) {
                            Text("\(Int(score.rounded()))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 2)
                                .background(Color.chart)
                        }
                    }
                }
            }
            .chartYScale(domain: 0 ... 110)
            .chartYAxis(.hidden)
            .chartXAxis {
                AxisMarks(values: .stride(by: .day)) { _ in
                    AxisValueLabel(format: .dateTime.weekday(.abbreviated), centered: true)
                }
            }
            .frame(height: 110)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Recovery over the last \(nights.count) nights")
            .accessibilityValue(nights.map { night in
                let day = night.night.formatted(.dateTime.weekday(.wide))
                return night.recoveryScore.map { "\(day) \(Int($0.rounded())) percent" } ?? "\(day) not recorded"
            }.joined(separator: ", "))
            if let usual {
                Text("Dashed line: your usual, \(Int(usual.rounded()))%").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
