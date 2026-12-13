import Foundation

public enum ValidationError: LocalizedError {
  case missingCompanyOrRole, invalidSalaryRange, invalidDate
  public var errorDescription: String? {
    switch self {
    case .missingCompanyOrRole: "Company and role are required."
    case .invalidSalaryRange: "Minimum salary cannot exceed maximum salary."
    case .invalidDate: "Applied date must use YYYY-MM-DD."
    }
  }
}

/// `keepingDate` is the applied date already stored for this application. It is accepted as it is, so a
/// legacy row with an unusual date can still be edited; a new or changed date must be canonical.
public func validate(_ application: Application, keepingDate stored: String? = nil) throws {
  guard !application.company.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
    !application.roleTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  else { throw ValidationError.missingCompanyOrRole }
  if let min = application.salaryMin, let max = application.salaryMax, min > max {
    throw ValidationError.invalidSalaryRange
  }
  if let date = application.appliedDate, !date.isEmpty, date != stored,
    !isCanonicalDay(date)
  {
    throw ValidationError.invalidDate
  }
}

/// Exactly `YYYY-MM-DD` naming a real day. The dashboard and the applied-date sort compare these as
/// text, so `2026-1-5`, `26-01-05` or `2026-02-30` (which a date formatter quietly reads as 2 March)
/// must never be stored.
public func isCanonicalDay(_ text: String) -> Bool {
  guard text.utf8.count == 10,
    text.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil,
    let parsed = DateFormatter.canonicalDay.date(from: text)
  else { return false }
  return DateFormatter.canonicalDay.string(from: parsed) == text
}
extension DateFormatter {
  /// UTC, so no time-zone transition can make a real day unparseable. Only for checking day strings;
  /// `isoDate` stays in the local zone because it also names today's date.
  static let canonicalDay: DateFormatter = {
    let f = DateFormatter()
    f.calendar = Calendar(identifier: .gregorian)
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "UTC")
    f.dateFormat = "yyyy-MM-dd"
    return f
  }()

  static let isoDate: DateFormatter = {
    let f = DateFormatter()
    f.calendar = Calendar(identifier: .gregorian)
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd"
    return f
  }()
}
