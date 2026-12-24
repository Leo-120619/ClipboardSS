import Foundation

/// Times and sizes the way the Devices page says them.
public enum EventTime {
    /// When something happened: "just now", "5 min. ago", "2:05 PM", "yesterday, 2:05 PM", "Dec 3, 2:05 PM".
    /// - Parameters:
    ///   - clock: Formats a time for the user's locale.
    ///   - monthDay: Formats a date without its year for the user's locale.
    public static func text(
        _ time: Date,
        now: Date,
        calendar: Calendar = .current,
        clock: (Date) -> String = EventTime.clock,
        monthDay: (Date) -> String = EventTime.monthDay
    ) -> String {
        let elapsed = now.timeIntervalSince(time)
        if elapsed < 60 { return "just now" }
        if elapsed < 60 * 60 { return "\(Int(elapsed / 60)) min. ago" }
        if calendar.isDate(time, inSameDayAs: now) { return clock(time) }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(time, inSameDayAs: yesterday) {
            return "yesterday, \(clock(time))"
        }
        return "\(monthDay(time)), \(clock(time))"
    }

    public static func clock(_ time: Date) -> String {
        time.formatted(date: .omitted, time: .shortened)
    }

    public static func monthDay(_ time: Date) -> String {
        time.formatted(.dateTime.month(.abbreviated).day())
    }

    /// "820 KB", "4.2 MB", "1.3 GB".
    public static func byteCountText(_ bytes: Int64) -> String {
        if bytes < 1000 { return "\(bytes) bytes" }
        let units = ["KB", "MB", "GB", "TB"]
        var value = Double(bytes) / 1000
        var unit = 0
        while value >= 999.5, unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        return String(format: value < 10 && unit > 0 ? "%.1f" : "%.0f", value) + " " + units[unit]
    }
}
