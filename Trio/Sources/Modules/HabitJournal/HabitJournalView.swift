import SwiftUI

/// Settings > Journal: any recent day, the calendar, and how each habit goes with time in range.
struct HabitJournalView: View {
    @ObservedObject var model: HabitJournalModel
    /// Brings in the latest glucose, sleep and workouts.
    let refresh: () async -> Void

    @State private var day: HabitDay
    @State private var answers: [String: HabitAnswer]
    /// The saved answers this page last took in.
    @State private var base: [String: HabitAnswer]
    @State private var picking = false
    /// Where he was going when he had unsaved answers.
    @State private var leaving: Leaving?
    @AppStorage("review.auto") private var workoutSync = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppState.self) private var appState

    private enum Leaving: Equatable { case back, day(HabitDay) }

    init(model: HabitJournalModel, refresh: @escaping () async -> Void) {
        self.model = model
        self.refresh = refresh
        let today = model.today()
        _day = State(initialValue: today)
        _answers = State(initialValue: model.opening(today))
        _base = State(initialValue: model.typed(today))
    }

    private var changed: Bool { answers != model.typed(day) }

    var body: some View {
        Group {
            if model.archive.active.isEmpty {
                HabitPickerView(model: model, closes: false)
            } else {
                page
            }
        }
        .task { await refresh() }
    }

    private var page: some View {
        Form {
            Section {
                NavigationLink("Impacts") { HabitImpactsView(model: model) }
                NavigationLink("Calendar") { HabitCalendarView(model: model) { go(to: $0) } }
            }
            .listRowBackground(Color.chart)

            Section { dayBar }.listRowBackground(Color.chart)

            HabitAnswerRows(model: model, day: day, answers: $answers)

            Section {
                Toggle("Open each morning", isOn: $model.openEachMorning)
            } footer: {
                if !workoutSync {
                    Text(
                        "Workouts aren't filling in. Turn on Automatic sync in Settings → WHOOP → Workouts → Workout review."
                    )
                }
            }
            .listRowBackground(Color.chart)
        }
        .scrollContentBackground(.hidden)
        .background(appState.trioBackgroundColor(for: colorScheme))
        .navigationTitle("Journal")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(changed)
        .interactiveDismissDisabled(changed)
        .toolbar {
            if changed {
                ToolbarItem(placement: .cancellationAction) { Button("Back") { leaving = .back } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { _ = model.save(answers, for: day) } }
            } else {
                ToolbarItem(placement: .primaryAction) {
                    Button("Edit habits", systemImage: "pencil") { picking = true }
                }
            }
        }
        .sheet(isPresented: $picking) {
            NavigationStack {
                HabitPickerView(model: model)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { picking = false } } }
            }
        }
        .alert(
            "Discard your answers?",
            isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }),
            presenting: leaving
        ) { place in
            Button("Discard", role: .destructive) {
                model.drafts[day.key] = nil
                answers = model.typed(day)
                switch place {
                case .back: dismiss()
                case let .day(next): show(next)
                }
            }
            Button("Keep answering", role: .cancel) {}
        }
        .onChange(of: model.typed(day), initial: true) { _, now in
            answers = model.merged(answers, from: base, to: now)
            base = now
        }
        .onChange(of: answers) { model.drafts[day.key] = changed ? answers : nil }
    }

    private var dayBar: some View {
        HStack {
            arrow("Previous day", "chevron.left", to: day.adding(-1))
            Spacer()
            Text(title(day)).font(.headline).multilineTextAlignment(.center)
            Spacer()
            arrow("Next day", "chevron.right", to: day.adding(1))
        }
    }

    private func arrow(_ name: String, _ image: String, to next: HabitDay) -> some View {
        Button(name, systemImage: image) { go(to: next) }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .frame(minWidth: 44, minHeight: 44)
            .disabled(!model.archive.canEdit(next, today: model.today()))
    }

    private func title(_ day: HabitDay) -> String {
        if day == model.today() { return "Today" }
        if day == model.today().adding(-1) { return "Yesterday" }
        return day.date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
    }

    private func go(to next: HabitDay) { if changed { leaving = .day(next) } else { show(next) } }

    private func show(_ next: HabitDay) {
        day = next
        answers = model.opening(next)
        base = model.typed(next)
    }
}

extension HabitDay {
    /// For showing the date only.
    var date: Date { start(in: .current, hour: 12) }
}

// MARK: - Calendar

struct HabitCalendarView: View {
    @ObservedObject var model: HabitJournalModel
    let open: (HabitDay) -> Void

    @State private var monthsBack = 0
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppState.self) private var appState

    private let calendar = Calendar.current

    private var month: Date {
        let start = calendar.dateInterval(of: .month, for: model.today().date)?.start ?? Date()
        return calendar.date(byAdding: .month, value: -monthsBack, to: start) ?? start
    }

    /// Nil for the empty squares before the 1st.
    private var squares: [HabitDay?] {
        let count = calendar.range(of: .day, in: .month, for: month)?.count ?? 0
        let blanks = (calendar.component(.weekday, from: month) - calendar.firstWeekday + 7) % 7
        let first = HabitDay.calendarDate(month, calendar: calendar)
        return Array(repeating: nil, count: blanks) + (0 ..< count).map { first.adding($0) }
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Button("Earlier month", systemImage: "chevron.left") { monthsBack += 1 }
                        .frame(minWidth: 44, minHeight: 44)
                    Spacer()
                    Text(month.formatted(.dateTime.month(.wide).year())).font(.headline)
                    Spacer()
                    Button("Later month", systemImage: "chevron.right") { monthsBack -= 1 }
                        .frame(minWidth: 44, minHeight: 44)
                        .disabled(monthsBack == 0)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 7), spacing: 4) {
                    ForEach(0 ..< 7, id: \.self) { index in
                        Text(calendar.veryShortStandaloneWeekdaySymbols[(index + calendar.firstWeekday - 1) % 7])
                            .font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                    ForEach(Array(squares.enumerated()), id: \.offset) { _, day in
                        if let day { square(day) } else { Color.clear.frame(height: 44) }
                    }
                }
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            } footer: {
                Text("A dot means you answered that day. Tap one of the last 14 days to change it.")
            }
            .listRowBackground(Color.chart)
        }
        .scrollContentBackground(.hidden)
        .background(appState.trioBackgroundColor(for: colorScheme))
        .navigationTitle("Calendar")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func square(_ day: HabitDay) -> some View {
        let answered = model.answered(day)
        let editable = model.archive.canEdit(day, today: model.today())
        return Button {
            open(day)
            dismiss()
        } label: {
            VStack(spacing: 3) {
                Text("\(calendar.component(.day, from: day.date))")
                    .fontWeight(day == model.today() ? .bold : .regular)
                    .foregroundStyle(editable ? Color.primary : Color.secondary)
                Circle().fill(answered ? Color.accentColor : Color.clear).frame(width: 6, height: 6)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderless)
        .disabled(!editable)
        .accessibilityLabel(
            day.date.formatted(date: .long, time: .omitted) + (answered ? ", answered" : ", not answered")
        )
    }
}

// MARK: - Impacts

extension HabitImpact {
    static let caution = "These are links, not causes. Don't change insulin settings because of them."

    var label: String {
        switch level {
        case .early: return "Early"
        case .negligible: return "Negligible"
        case .unclear: return "Not clear yet"
        case .significant: return "Significant"
        case let .locked(yes, no):
            let needs = [(yes, "yes"), (no, "no")].filter { $0.0 > 0 }
                .map { "\($0.0) more \($0.1) \($0.0 == 1 ? "day" : "days")" }
            return "Needs " + needs.joined(separator: " and ")
        }
    }

    /// Whole points with a sign, such as "-12 points".
    var pointsText: String? {
        points.map {
            let whole = Int($0.rounded())
            return (whole > 0 ? "+" : "") + "\(whole) \(abs(whole) == 1 ? "point" : "points")"
        }
    }
}

struct HabitImpactsView: View {
    @ObservedObject var model: HabitJournalModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppState.self) private var appState

    var body: some View {
        let impacts = model.impacts()
        Form {
            Section {
                Text("How your time in range (70 to 180) on yes days compares with no days, over the last 90 days.")
            } footer: {
                Text(HabitImpact.caution)
            }
            .listRowBackground(Color.chart)
            list("Impacts", impacts.filter { $0.points != nil })
            list("Still learning", impacts.filter { $0.points == nil })
        }
        .scrollContentBackground(.hidden)
        .background(appState.trioBackgroundColor(for: colorScheme))
        .navigationTitle("Impacts")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private func list(_ title: String, _ impacts: [HabitImpact]) -> some View {
        if !impacts.isEmpty {
            Section(title) {
                ForEach(impacts) { impact in
                    if let habit = model.habit(impact.id) {
                        NavigationLink { HabitImpactDetailView(model: model, habit: habit, impact: impact) } label: {
                            row(habit, impact)
                        }
                    }
                }
            }
            .listRowBackground(Color.chart)
        }
    }

    private func row(_ habit: Habit, _ impact: HabitImpact) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(habit.name).fixedSize()
                    Spacer(minLength: 12)
                    points(impact).fixedSize()
                }
                VStack(alignment: .leading) {
                    Text(habit.name)
                    points(impact)
                }
            }
            Text("\(impact.label) · \(impact.yesDays) yes, \(impact.noDays) no")
                .font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func points(_ impact: HabitImpact) -> some View {
        if let text = impact.pointsText {
            Text(text).fontWeight(.semibold)
                .foregroundStyle(
                    impact.level != .significant ? Color.primary : (impact.points ?? 0) < 0 ? Color.loopRed : Color.loopGreen
                )
        }
    }
}

struct HabitImpactDetailView: View {
    @ObservedObject var model: HabitJournalModel
    let habit: Habit
    let impact: HabitImpact
    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppState.self) private var appState

    var body: some View {
        Form {
            Section {
                LabeledContent("Result", value: impact.label)
                if let text = impact.pointsText { LabeledContent("Time in range", value: text) }
                LabeledContent("Days counted", value: "\(impact.yesDays) yes, \(impact.noDays) no")
            } footer: {
                Text(HabitImpact.caution)
            }
            .listRowBackground(Color.chart)

            if let yes = impact.yes, let no = impact.no {
                Section("Average day") {
                    compare("In range", percent(yes.inRange), percent(no.inRange))
                    compare("Below 70", percent(yes.below), percent(no.below))
                    compare("Above 180", percent(yes.above), percent(no.above))
                    compare("Average glucose", "\(Int(yes.average.rounded())) mg/dL", "\(Int(no.average.rounded())) mg/dL")
                    compare(
                        "In range, midnight to 6 AM",
                        yes.overnight.map(percent) ?? "No data", no.overnight.map(percent) ?? "No data"
                    )
                }
                .listRowBackground(Color.chart)
            }

            Section("Last 3 months") { HabitLogGrid(model: model, habit: habit) }
                .listRowBackground(Color.chart)
        }
        .scrollContentBackground(.hidden)
        .background(appState.trioBackgroundColor(for: colorScheme))
        .navigationTitle(habit.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }

    private func compare(_ name: String, _ yes: String, _ no: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.subheadline).foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text("Yes days: \(yes)").fixedSize()
                    Spacer(minLength: 12)
                    Text("No days: \(no)").fixedSize()
                }
                VStack(alignment: .leading) {
                    Text("Yes days: \(yes)")
                    Text("No days: \(no)")
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Every answer from the last 13 weeks, oldest first.
private struct HabitLogGrid: View {
    @ObservedObject var model: HabitJournalModel
    let habit: Habit

    var body: some View {
        let today = model.today()
        let days = (0 ..< 91).map { today.adding($0 - 90) }
        let answers = days.map { model.archive.answers[$0.key]?[habit.id]?.yes }
        VStack(alignment: .leading, spacing: 10) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 13), spacing: 6) {
                ForEach(Array(answers.enumerated()), id: \.offset) { _, yes in mark(yes) }
            }
            HStack(spacing: 14) {
                legend(true, "Yes")
                legend(false, "No")
                legend(nil, "Blank")
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(answers.filter { $0 == true }.count) yes days and \(answers.filter { $0 == false }.count) no days logged in the last 3 months"
        )
    }

    private func mark(_ yes: Bool?) -> some View {
        Image(systemName: yes == true ? "circle.fill" : yes == false ? "circle" : "minus")
            .font(.system(size: 12))
            .foregroundStyle(yes == nil ? Color.secondary.opacity(0.4) : Color.accentColor)
            .frame(height: 16)
    }

    private func legend(_ yes: Bool?, _ name: String) -> some View {
        HStack(spacing: 4) {
            mark(yes)
            Text(name)
        }
    }
}
