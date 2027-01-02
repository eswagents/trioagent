import SwiftUI

/// The yes-or-no rows for one day. Used by the morning page and by Settings > Journal.
struct HabitAnswerRows: View {
    @ObservedObject var model: HabitJournalModel
    let day: HabitDay
    @Binding var answers: [String: HabitAnswer]

    var body: some View {
        Section {
            ForEach(model.activeHabits) { habit in
                HabitAnswerRow(habit: habit, answer: $answers[habit.id])
            }
        } footer: {
            Text("Leave anything you're not sure about blank. Blank days aren't counted.")
        }
        .listRowBackground(Color.chart)

        Section("From WHOOP") {
            ForEach(HabitLibrary.automatic) { habit in
                LabeledContent(habit.name) {
                    Text(model.archive.answers[day.key]?[habit.id].map { $0.yes ? "Yes" : "No" } ?? "Not recorded")
                }
            }
        }
        .listRowBackground(Color.chart)

        if let problem = model.problem {
            Section { Label(problem, systemImage: "exclamationmark.triangle") }
                .listRowBackground(Color.chart)
        }
    }
}

private struct HabitAnswerRow: View {
    let habit: Habit
    @Binding var answer: HabitAnswer?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(habit.question).fixedSize()
                    Spacer(minLength: 12)
                    choices
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(habit.question)
                    choices
                }
            }
            if answer?.yes == true { detail }
        }
        .padding(.vertical, 2)
    }

    private var choices: some View {
        HStack(spacing: 8) {
            choice("No", yes: false)
            choice("Yes", yes: true)
        }
    }

    private func choice(_ title: String, yes: Bool) -> some View {
        let chosen = answer?.yes == yes
        return Button {
            answer = chosen ? nil : HabitAnswer(yes: yes)
        } label: {
            // A Label in a Form row hides its words here, so the two parts are laid out by hand.
            HStack(spacing: 6) {
                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(chosen ? Color.accentColor : Color.secondary)
                Text(title).fontWeight(chosen ? .semibold : .regular)
            }
            .font(.subheadline)
            .fixedSize()
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(chosen ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(habit.name), \(title)")
        .accessibilityHint(chosen ? "Clears this answer" : "")
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    @ViewBuilder private var detail: some View {
        switch habit.detail {
        case .none:
            EmptyView()
        case .amount:
            Stepper(value: amount, in: 0 ... 50, step: 1) {
                Text(answer?.amount.map { "\(Int($0)) \(habit.unit ?? "")" } ?? "How many? (optional)")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            .accessibilityLabel("\(habit.name), how many")
        case .time:
            if answer?.minutes == nil {
                Button("Add a time (optional)") { answer?.minutes = 20 * 60 }
                    .font(.subheadline)
                    .accessibilityLabel("\(habit.name), add a time")
            } else {
                HStack {
                    DatePicker("Time", selection: time, displayedComponents: .hourAndMinute)
                        .font(.subheadline)
                    Button("Remove time", systemImage: "xmark.circle.fill") { answer?.minutes = nil }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("\(habit.name), remove time")
                }
            }
        }
    }

    /// Zero means no amount was given.
    private var amount: Binding<Double> {
        Binding(get: { answer?.amount ?? 0 }, set: { answer?.amount = $0 > 0 ? $0 : nil })
    }

    private var time: Binding<Date> {
        Binding(
            get: {
                let minutes = answer?.minutes ?? 0
                return Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date()
            },
            set: {
                let parts = Calendar.current.dateComponents([.hour, .minute], from: $0)
                answer?.minutes = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            }
        )
    }
}

/// The page that opens by itself each morning, asking about yesterday.
struct HabitCheckInView: View {
    @ObservedObject var model: HabitJournalModel
    let day: HabitDay

    @State private var answers: [String: HabitAnswer]
    @State private var asking = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppState.self) private var appState

    init(model: HabitJournalModel, day: HabitDay) {
        self.model = model
        self.day = day
        _answers = State(initialValue: model.drafts[day.key] ?? model.typed(day))
    }

    private var changed: Bool { answers != model.typed(day) }

    var body: some View {
        NavigationStack {
            if model.archive.active.isEmpty {
                HabitPickerView(model: model, closes: false)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Not now") { dismiss() } } }
            } else {
                Form { HabitAnswerRows(model: model, day: day, answers: $answers) }
                    .scrollContentBackground(.hidden)
                    .background(appState.trioBackgroundColor(for: colorScheme))
                    .navigationTitle("Yesterday")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { if changed { asking = true } else { dismiss() } }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save") { if model.save(answers, for: day) { dismiss() } }
                                .disabled(!changed)
                        }
                    }
            }
        }
        .interactiveDismissDisabled(changed)
        .alert("Discard your answers?", isPresented: $asking) {
            Button("Discard", role: .destructive) {
                model.drafts[day.key] = nil
                answers = model.typed(day)
                dismiss()
            }
            Button("Keep answering", role: .cancel) {}
        }
        .onChange(of: answers) { model.drafts[day.key] = changed ? answers : nil }
    }
}

/// Choosing which habits to be asked about. Nothing is chosen ahead of time.
struct HabitPickerView: View {
    @ObservedObject var model: HabitJournalModel
    /// False when it is the first thing on a page that stays open.
    var closes = true

    @State private var chosen: [String]
    @State private var search = ""
    @State private var adding = false
    @State private var newName = ""
    @State private var newDetail = HabitDetail.none
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppState.self) private var appState

    init(model: HabitJournalModel, closes: Bool = true) {
        self.model = model
        self.closes = closes
        _chosen = State(initialValue: model.archive.active)
    }

    private var groups: [(name: String, habits: [Habit])] {
        let words = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let own = model.archive.custom.filter { words.isEmpty || $0.name.lowercased().contains(words) }
        let found = own + HabitLibrary.search(search)
        var names: [String] = []
        for habit in found where !names.contains(habit.category) { names.append(habit.category) }
        return names.map { name in (name, found.filter { $0.category == name }) }
    }

    var body: some View {
        List {
            Section {
                Button("Add your own", systemImage: "plus") { adding = true }
            } footer: {
                Text(chosen.count > 10 ? "\(chosen.count) chosen. 10 or fewer is easier to keep up." : "\(chosen.count) chosen")
            }
            .listRowBackground(Color.chart)

            ForEach(groups, id: \.name) { group in
                Section(group.name) { ForEach(group.habits, content: row) }
                    .listRowBackground(Color.chart)
            }

            if let problem = model.problem {
                Section { Label(problem, systemImage: "exclamationmark.triangle") }
                    .listRowBackground(Color.chart)
            }
        }
        .scrollContentBackground(.hidden)
        .background(appState.trioBackgroundColor(for: colorScheme))
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search habits")
        .navigationTitle("Pick your habits")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { if model.setActive(chosen), closes { dismiss() } }
                    .disabled(chosen.isEmpty && model.archive.active.isEmpty)
            }
        }
        .alert("Add your own", isPresented: $adding) {
            TextField("Habit name", text: $newName)
            Button("Add yes or no") { add(.none) }
            Button("Add with an amount") { add(.amount) }
            Button("Add with a time") { add(.time) }
            Button("Cancel", role: .cancel) { newName = "" }
        } message: {
            Text("An amount or time is optional each day. Impacts compare yes and no days only.")
        }
    }

    private func row(_ habit: Habit) -> some View {
        let isChosen = chosen.contains(habit.id)
        return Button {
            if isChosen { chosen.removeAll { $0 == habit.id } } else { chosen.append(habit.id) }
        } label: {
            HStack {
                Text(habit.name).foregroundStyle(Color.primary)
                Spacer()
                Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isChosen ? Color.accentColor : Color.secondary)
            }
        }
        .accessibilityLabel(habit.name)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private func add(_ detail: HabitDetail) {
        if let habit = model.addCustom(name: newName, detail: detail), !chosen.contains(habit.id),
           !HabitLibrary.automatic.contains(habit) { chosen.append(habit.id) }
        newName = ""
    }
}
