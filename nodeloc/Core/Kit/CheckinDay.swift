import Foundation

/// The check-in day as the backend counts it: a calendar day in Beijing time
/// (UTC+8), whatever the device's own time zone. A reader in Europe used to
/// see 签到 open again at their own midnight, hours before the server would
/// take it, and a reader in the Americas saw yesterday's check-in as today's.
nonisolated enum CheckinDay {
    static let timeZone = TimeZone(identifier: "Asia/Shanghai") ?? TimeZone(secondsFromGMT: 8 * 3600)!

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    /// `yyyy-MM-dd` of the check-in day `date` falls in, the same shape as
    /// the `day` the server answers a check-in with.
    static func key(for date: Date = Date()) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// When the check-in day after the one `date` falls in begins.
    static func nextStart(after date: Date = Date()) -> Date {
        let calendar = calendar
        let start = calendar.startOfDay(for: date)
        return calendar.date(byAdding: .day, value: 1, to: start) ?? date.addingTimeInterval(86_400)
    }
}
