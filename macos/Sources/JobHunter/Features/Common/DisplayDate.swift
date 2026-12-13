import Foundation

/// Readable dates for stored text. Legacy rows mix full timestamps with offsets and bare `yyyy-MM-dd` days.
enum DisplayDate {
  static func text(_ stored: String) -> String {
    let full = ISO8601DateFormatter()
    full.formatOptions = [.withInternetDateTime]
    if let date = full.date(from: stored) {
      return date.formatted(date: .abbreviated, time: .shortened)
    }
    if let date = DateFormatter.isoDate.date(from: stored) {
      return date.formatted(date: .abbreviated, time: .omitted)
    }
    return stored
  }

  static func today() -> String { IndiaTime.today() }
}
