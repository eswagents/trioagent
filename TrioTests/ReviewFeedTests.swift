import Foundation
import Testing
@testable import Trio

@MainActor @Suite("Review-only workout sources") struct ReviewFeedTests {
    @Test func csvPreviewNeverUpdatesLearnerLedger() async throws {
        let feed = ReviewFeed()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let end = formatter.string(from: Date() - 1800)
        let start = formatter.string(from: Date() - 3600)
        let csv =
            "Cycle timezone,Workout start time,Workout end time,Activity name,Activity Strain\nUTC+00:00,\(start),\(end),Walking,5.0"
        try Data(csv.utf8).write(to: file)
        let before = UserDefaults.standard.data(forKey: WhoopSessionLedger.defaultsKey)
        let success = await feed.preview(file)
        #expect(success)
        #expect(feed.sessions.first?.label == "Walk")
        #expect(UserDefaults.standard.data(forKey: WhoopSessionLedger.defaultsKey) == before)
        try Data("bad".utf8).write(to: file)
        let bad = await feed.preview(file)
        #expect(!bad)
        #expect(feed.sessions.count == 1)
    }

    @Test func privateRelayValidatesAddressAndKey() {
        let key = String(repeating: "a", count: 64)
        #expect(WhoopRelayAccess("https://review.example.workers.dev/", key)?.host == "review.example.workers.dev")
        for invalid in [
            "http://review.example.workers.dev",
            "review.example.workers.dev.attacker.invalid",
            "review.example.workers.dev:9000",
            "review.example.workers.dev/path",
            "user@review.example.workers.dev"
        ] {
            #expect(WhoopRelayAccess(invalid, key) == nil)
        }
        #expect(WhoopRelayAccess("review.example.workers.dev", "short") == nil)
    }
}
