import Foundation

/// Instants are stored as ISO-8601 text with the *local* UTC offset, e.g. `2026-08-16T04:43:48+05:30`.
/// This matches the legacy app's format, so legacy and native rows sort consistently as text.
enum Timestamp {
  static func now(_ date: Date = Date(), timeZone: TimeZone = .current) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    formatter.timeZone = timeZone
    return formatter.string(from: date)
  }
}

/// "Today" is India time, as in the web app, wherever the Mac is. Only the day is: stored timestamps
/// keep the Mac's own offset, and `DateFormatter.isoDate` (which also reads stored days for display)
/// stays local.
enum IndiaTime {
  static let timeZone = TimeZone(identifier: "Asia/Kolkata")!

  private static let dayFormatter: DateFormatter = {
    let f = DateFormatter()
    f.calendar = Calendar(identifier: .gregorian)
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = timeZone
    f.dateFormat = "yyyy-MM-dd"
    return f
  }()

  /// Today's date in India as `yyyy-MM-dd`.
  static func today(_ now: Date = Date()) -> String { dayFormatter.string(from: now) }
}

extension Calendar {
  /// Gregorian calendar whose weeks run Monday to Sunday, as the legacy dashboard defines them, in
  /// India time like "today".
  public static var mondayFirst: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = IndiaTime.timeZone
    calendar.firstWeekday = 2
    calendar.minimumDaysInFirstWeek = 4
    return calendar
  }
}
