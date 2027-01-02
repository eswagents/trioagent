import SwiftUI
import Swinject

/// Opens the journal by itself, once each morning. See `HabitMorning` for when it stays closed.
struct HabitMorningSheet: ViewModifier {
    let resolver: Resolver
    let alerts: TrioModalAlertScheduler

    @State private var day: HabitDay?
    @State private var shown: HabitDay?
    @State private var closedByAlarm = false

    func body(content: Content) -> some View {
        content
            .sheet(item: $day, onDismiss: closed) { HabitCheckInView(model: .shared, day: $0) }
            .task { await check() }
            .onReceive(Foundation.NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                Task { await check() }
            }
            // Sleep and workouts can arrive after the app opens.
            .onReceive(ReviewFeed.shared.$liveReadAt.dropFirst()) { _ in Task { await fillIn() } }
            .onReceive(resolver.resolve(WhoopService.self)!.$recovery.dropFirst()) { _ in Task { await fillIn() } }
            // Alarms show underneath a sheet, so the journal gets out of the way.
            .onReceive(alerts.$active) { active in
                guard !active.isEmpty, day != nil else { return }
                closedByAlarm = true
                day = nil
            }
    }

    private func fillIn() async {
        // The journal is locked with the phone.
        guard UIApplication.shared.applicationState == .active else { return }
        await HabitJournalModel.shared.refresh(from: resolver)
    }

    private func check() async {
        guard UIApplication.shared.applicationState == .active else { return }
        await fillIn()
        let glucose = await HabitGlucose.latest()
        guard let found = HabitJournalModel.shared.morningDay(
            glucose: glucose,
            somethingOpen: Self.somethingOpen,
            alertShowing: !alerts.active.isEmpty
        ) else { return }
        shown = found
        day = found
    }

    /// An alarm closing it is not him closing it, so it may open again.
    private func closed() {
        if let shown, !closedByAlarm { HabitJournalModel.shared.markShown(shown) }
        closedByAlarm = false
    }

    private static var somethingOpen: Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).contains { $0.rootViewController?.presentedViewController != nil }
    }
}
