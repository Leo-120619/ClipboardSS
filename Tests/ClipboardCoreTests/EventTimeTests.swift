import Foundation
import Testing
@testable import ClipboardCore

/// The same cases are in EventTimeTests.cs and time_text_test.dart.
@Suite("Event times")
struct EventTimeTests {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()

    private static func date(_ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private let now = EventTimeTests.date(24, 14, 5)

    private func text(_ time: Date) -> String {
        EventTime.text(
            time,
            now: now,
            calendar: Self.calendar,
            clock: { time in
                let parts = Self.calendar.dateComponents([.hour, .minute], from: time)
                return String(format: "%d:%02d", parts.hour ?? -1, parts.minute ?? -1)
            },
            monthDay: { "Dec \(Self.calendar.component(.day, from: $0))" }
        )
    }

    @Test("says when something happened")
    func whenItHappened() {
        #expect(text(now) == "just now")
        #expect(text(now.addingTimeInterval(5)) == "just now")
        #expect(text(now.addingTimeInterval(-59)) == "just now")
        #expect(text(now.addingTimeInterval(-60)) == "1 min. ago")
        #expect(text(now.addingTimeInterval(-59 * 60)) == "59 min. ago")
        #expect(text(now.addingTimeInterval(-60 * 60)) == "13:05")
        #expect(text(Self.date(24, 0, 1)) == "0:01")
        #expect(text(Self.date(23, 23, 59)) == "yesterday, 23:59")
        #expect(text(Self.date(22, 23, 59)) == "Dec 22, 23:59")
    }

    @Test("says how big a file is", arguments: [
        (0, "0 bytes"),
        (999, "999 bytes"),
        (1000, "1 KB"),
        (820_400, "820 KB"),
        (999_600, "1.0 MB"),
        (4_200_000, "4.2 MB"),
        (88_000_000, "88 MB"),
        (1_320_000_000, "1.3 GB"),
    ] as [(Int64, String)])
    func fileSizes(bytes: Int64, expected: String) {
        #expect(EventTime.byteCountText(bytes) == expected)
    }
}
