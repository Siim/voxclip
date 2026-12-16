import Foundation
import Testing
@testable import VoxClipCore

@Suite("Home recent open history and metadata")
struct RecentOpenHistoryTests {
    @Test func recordsRoundTripsMovesAndCapsLocalLastOpenedTimestamps() {
        #expect(RecentOpenHistory.settingsKey == "ui.recentOpenedAt")
        let base = Date(timeIntervalSince1970: 1_792_944_000) // 2026-10-25T16:00:00Z
        var history = RecentOpenHistory()
        history.record(path: "/takes/small-hours.voxclip", at: base)
        history.record(path: "/takes/room-between.voxclip", at: base.addingTimeInterval(120))
        let encoded = history.encoded()
        let decoded = RecentOpenHistory(encoded)
        #expect(decoded.openedAt(for: "/takes/small-hours.voxclip") == base)
        #expect(decoded.openedAt(for: "/takes/room-between.voxclip") == base.addingTimeInterval(120))

        var moved = decoded
        moved.move(from: "/takes/small-hours.voxclip", to: "/takes/small-hours-v2.voxclip", at: base.addingTimeInterval(240))
        #expect(moved.openedAt(for: "/takes/small-hours.voxclip") == nil)
        #expect(moved.openedAt(for: "/takes/small-hours-v2.voxclip") == base.addingTimeInterval(240))

        moved.remove(path: "/takes/room-between.voxclip")
        #expect(moved.openedAt(for: "/takes/room-between.voxclip") == nil)

        var many = RecentOpenHistory()
        for index in 0..<60 {
            many.record(path: "/takes/take-\(index).voxclip", at: base.addingTimeInterval(Double(index) * 60))
        }
        let capped = RecentOpenHistory(many.encoded())
        #expect(capped.entries.count == RecentOpenHistory.maxEntries)
        #expect(capped.openedAt(for: "/takes/take-0.voxclip") == nil)
        #expect(capped.openedAt(for: "/takes/take-59.voxclip") != nil)
    }

    @Test func continueOpenedLineUsesLastOpenedAndFallsBackHonestlyToEdited() {
        let relative = { (date: Date, _: Date) -> String in
            let delta = Int(date.timeIntervalSince1970)
            switch delta {
            case 100: return "Today"
            case 200: return "Yesterday"
            case 300: return "Friday"
            default: return "Dec 12"
            }
        }
        let today = Date(timeIntervalSince1970: 100)
        let yesterday = Date(timeIntervalSince1970: 200)
        let friday = Date(timeIntervalSince1970: 300)
        let dec12 = Date(timeIntervalSince1970: 400)

        #expect(RecentOpenHistory.continueOpenedLine(lastOpenedAt: today, modifiedAt: dec12, isOpen: false, now: today, relativeDay: relative) == "Last opened today")
        #expect(RecentOpenHistory.continueOpenedLine(lastOpenedAt: yesterday, modifiedAt: dec12, isOpen: false, now: today, relativeDay: relative) == "Last opened yesterday")
        #expect(RecentOpenHistory.continueOpenedLine(lastOpenedAt: friday, modifiedAt: dec12, isOpen: false, now: today, relativeDay: relative) == "Last opened Friday")
        #expect(RecentOpenHistory.continueOpenedLine(lastOpenedAt: dec12, modifiedAt: today, isOpen: false, now: today, relativeDay: relative) == "Last opened Dec 12")
        #expect(RecentOpenHistory.continueOpenedLine(lastOpenedAt: nil, modifiedAt: today, isOpen: false, now: today, relativeDay: relative) == "Edited today")
        #expect(RecentOpenHistory.continueOpenedLine(lastOpenedAt: nil, modifiedAt: yesterday, isOpen: false, now: today, relativeDay: relative) == "Edited yesterday")
        #expect(RecentOpenHistory.continueOpenedLine(lastOpenedAt: nil, modifiedAt: dec12, isOpen: false, now: today, relativeDay: relative) == "Edited Dec 12")
        #expect(RecentOpenHistory.continueOpenedLine(lastOpenedAt: dec12, modifiedAt: dec12, isOpen: true, now: today, relativeDay: relative) == "Open now")
    }

    @Test func formatsFullTakeTagContinueSummaryAndCardMeta() {
        #expect(RecentOpenHistory.fullTakeTag(durationSeconds: 156) == "FULL TAKE / 02:36")
        #expect(RecentOpenHistory.fullTakeTag(durationSeconds: 45) == "FULL TAKE / 00:45")
        #expect(RecentOpenHistory.fullTakeTag(durationSeconds: 3661) == "FULL TAKE / 1:01:01")
        #expect(RecentOpenHistory.fullTakeTag(durationSeconds: nil) == "FULL TAKE")
        #expect(RecentOpenHistory.fullTakeTag(durationSeconds: -1) == "FULL TAKE")
        #expect(RecentOpenHistory.fullTakeTag(durationSeconds: .infinity) == "FULL TAKE")
        #expect(RecentOpenHistory.fullTakeTag(durationSeconds: .nan) == "FULL TAKE")
        #expect(RecentOpenHistory.fullTakeTag(durationSeconds: 1e30) == "FULL TAKE / 596523:14:07")
        #expect(RecentOpenHistory.shortDuration(1e30) == "596523:14:07")
        #expect(RecentOpenHistory.shortDuration(.infinity) == "0:00")

        #expect(RecentOpenHistory.continueSummary(keptClips: 3, editedDuration: 156, sourceDuration: 200) == "3 clips · 2:36 edited")
        #expect(RecentOpenHistory.continueSummary(keptClips: 1, editedDuration: 45, sourceDuration: 90) == "1 clip · 0:45 edited")
        #expect(RecentOpenHistory.continueSummary(keptClips: 0, editedDuration: nil, sourceDuration: 156) == "No clips yet · 2:36")
        #expect(RecentOpenHistory.continueSummary(keptClips: 2, editedDuration: nil, sourceDuration: nil) == "2 clips")

        #expect(RecentOpenHistory.cardMeta(keptClips: 5, day: "Today", isOpen: false) == "5 clips · Today")
        #expect(RecentOpenHistory.cardMeta(keptClips: 1, day: "Yesterday", isOpen: false) == "1 clip · Yesterday")
        #expect(RecentOpenHistory.cardMeta(keptClips: 0, day: "Dec 12", isOpen: false) == "No clips yet · Dec 12")
        #expect(RecentOpenHistory.cardMeta(keptClips: 3, day: "Today", isOpen: true) == "3 clips · Open now")
    }
}
