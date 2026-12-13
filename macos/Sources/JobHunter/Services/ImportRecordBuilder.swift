import Foundation

/// Turns a dictionary of cell text into an `ImportRecord`. CSV rows and JSON objects share this path, so
/// both get the same alias handling, validation and source inference.
enum ImportRecordBuilder {
  /// Header aliases from the legacy importer, applied before any matching or inference.
  static let aliases: [String: String] = [
    "title": "role_title", "role": "role_title", "url": "jd_url", "job_url": "jd_url",
    "job_posting_url": "jd_url", "mode": "work_mode", "jd": "job_description",
    "description": "job_description",
  ]

  static func canonicalKey(_ raw: String) -> String {
    var key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if key.hasPrefix("\u{FEFF}") { key.removeFirst() }
    return aliases[key] ?? key
  }

  static func clean(_ value: String?) -> String? {
    guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
      return nil
    }
    return text
  }

  /// Lower-cases and treats spaces or dashes as underscores, so `HR Screen` reads as `hr_screen`.
  private static func enumKey(_ text: String) -> String {
    text.lowercased().replacingOccurrences(of: " ", with: "_").replacingOccurrences(
      of: "-", with: "_")
  }

  static func record(from cells: [String: String], rowNumber: Int) -> ImportRecord? {
    func cell(_ key: String) -> String? { clean(cells[key]) }
    var problems: [String] = []
    var provided = Set<ImportField>()
    var inferred: [ImportField: String] = [:]
    var application = Application(company: "", roleTitle: "")

    var explicitID: Int64?
    if let raw = cell("id") {
      if let id = Int64(raw), id > 0 {
        explicitID = id
        application.id = id
      } else if Int64(raw) != 0 {
        problems.append("id \"\(raw)\" is not a valid number.")
      }
    }

    if let value = cell("company") {
      application.company = value
      provided.insert(.company)
    }
    if let value = cell("role_title") {
      application.roleTitle = value
      provided.insert(.roleTitle)
    }
    if let value = cell("location") {
      application.location = value
      provided.insert(.location)
    }
    if let value = cell("jd_url") {
      application.jdURL = value
      provided.insert(.jdURL)
    }
    if let value = cell("job_description") {
      application.jobDescription = value
      provided.insert(.jobDescription)
    }
    if let value = cell("applied_date") {
      application.appliedDate = value
      provided.insert(.appliedDate)
    }
    if let value = cell("notes") {
      application.notes = value
      provided.insert(.notes)
    }
    if let value = cell("work_mode") {
      if let mode = WorkMode(rawValue: enumKey(value)) {
        application.workMode = mode
        provided.insert(.workMode)
      } else {
        problems.append(
          "work_mode \"\(value)\" is not recognised (use remote, hybrid, onsite, freelance or unknown)."
        )
      }
    }
    if let value = cell("status") {
      if let status = ApplicationStatus(rawValue: enumKey(value)) {
        application.status = status
        provided.insert(.status)
      } else {
        problems.append(
          "status \"\(value)\" is not recognised (use \(ApplicationStatus.allCases.map(\.rawValue).joined(separator: ", ")))."
        )
      }
    }
    if let value = cell("source") {
      if let source = ApplicationSource(rawValue: enumKey(value)) {
        application.source = source
        provided.insert(.source)
      } else {
        problems.append("source \"\(value)\" is not recognised.")
      }
    } else if let inferredSource = SourceInference.source(from: application.jdURL) {
      application.source = inferredSource
      provided.insert(.source)
      inferred[.source] = "Inferred from the job URL"
    }
    for (key, field) in [("salary_min", ImportField.salaryMin), ("salary_max", .salaryMax)] {
      guard let value = cell(key) else { continue }
      let cleaned = value.replacingOccurrences(of: ",", with: "")
      if let number = Double(cleaned), number.isFinite, number >= 0 {
        if field == .salaryMin {
          application.salaryMin = number
        } else {
          application.salaryMax = number
        }
        provided.insert(field)
      } else {
        problems.append("\(key) \"\(value)\" is not a valid non-negative number.")
      }
    }
    if let value = cell("inactive_at") {
      // Any other text (such as "false") would silently hide the application.
      if Self.isTimestamp(value) {
        application.inactiveAt = value
      } else {
        problems.append("inactive_at \"\(value)\" is not a date or an ISO 8601 timestamp.")
      }
    }

    // Rows with nothing in them are spacing, not records.
    if provided.isEmpty && explicitID == nil && problems.isEmpty { return nil }
    return ImportRecord(
      application: application, explicitID: explicitID, provided: provided, inferred: inferred,
      problems: problems, rowNumber: rowNumber)
  }

  /// A date (`2026-10-14`) or an ISO 8601 timestamp with a time zone, as both apps write them.
  static func isTimestamp(_ text: String) -> Bool {
    if isCanonicalDay(text) { return true }
    let formatter = ISO8601DateFormatter()
    for options: ISO8601DateFormatter.Options in [
      [.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds],
    ] {
      formatter.formatOptions = options
      if formatter.date(from: text) != nil { return true }
    }
    return false
  }
}
