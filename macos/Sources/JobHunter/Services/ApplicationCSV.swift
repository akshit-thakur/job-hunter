import Foundation

public enum CSVError: LocalizedError, Equatable {
  case notUTF8
  case unterminatedQuote
  case noRecognisedColumns

  public var errorDescription: String? {
    switch self {
    case .notUTF8: "The file is not UTF-8 text. Re-save it as CSV (UTF-8) and try again."
    case .unterminatedQuote: "The file has an opening quote that is never closed."
    case .noRecognisedColumns:
      "No recognised columns. The first row must name columns such as company and role_title."
    }
  }
}

public enum ApplicationCSV {
  public static let headers = [
    "id", "company", "role_title", "location", "work_mode", "source", "jd_url", "salary_min",
    "salary_max", "status", "job_description", "applied_date", "notes", "created_at",
    "updated_at", "inactive_at",
  ]

  // MARK: Export

  /// RFC 4180 CSV with CRLF line endings. Text that a spreadsheet would run as a formula is prefixed
  /// with a tab, which keeps the visible value and is removed again on import.
  public static func export(_ records: [Application]) -> Data {
    var lines = [headers.joined(separator: ",")]
    for a in records {
      let fields: [String] = [
        a.id.map(String.init) ?? "", guarded(a.company), guarded(a.roleTitle),
        // Stored legacy text the app has no name for is exported as stored, not as its fallback.
        guarded(a.location), guarded(a.unrecognized["work_mode"] ?? a.workMode.rawValue),
        guarded(a.unrecognized["source"] ?? a.source.rawValue), guarded(a.jdURL),
        a.salaryMin.map(formatNumber) ?? "", a.salaryMax.map(formatNumber) ?? "",
        guarded(a.unrecognized["status"] ?? a.status.rawValue), guarded(a.jobDescription), a.appliedDate ?? "", guarded(a.notes),
        a.createdAt ?? "", a.updatedAt ?? "", a.inactiveAt ?? "",
      ]
      lines.append(fields.map(escape).joined(separator: ","))
    }
    return (lines.joined(separator: "\r\n") + "\r\n").data(using: .utf8)!
  }

  private static func guarded(_ value: String?) -> String {
    guard let value, let first = value.unicodeScalars.first else { return "" }
    return ["=", "+", "-", "@"].contains(Character(first)) ? "\t" + value : value
  }

  private static func escape(_ value: String) -> String {
    // Scalars, not Characters: "\r\n" is one Character and would match neither "\r" nor "\n".
    value.unicodeScalars.contains(where: { ",\"\n\r".unicodeScalars.contains($0) })
      ? "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : value
  }

  // MARK: Import

  public static func parse(_ data: Data) throws -> [ImportRecord] {
    guard var text = String(data: data, encoding: .utf8) else { throw CSVError.notUTF8 }
    if text.unicodeScalars.first == "\u{FEFF}" { text = String(text.unicodeScalars.dropFirst()) }
    let rows = try parseRows(text)
    guard let header = rows.first else { return [] }

    var positions: [String: Int] = [:]
    for (index, name) in header.enumerated() {
      let key = ImportRecordBuilder.canonicalKey(name)
      if !key.isEmpty, positions[key] == nil { positions[key] = index }
    }
    guard positions["company"] != nil || positions["role_title"] != nil || positions["id"] != nil
    else { throw CSVError.noRecognisedColumns }

    var records: [ImportRecord] = []
    for (offset, row) in rows.dropFirst().enumerated() {
      var cells: [String: String] = [:]
      for (key, index) in positions where index < row.count {
        var value = row[index]
        // Undo the export-time formula guard.
        if value.hasPrefix("\t") { value.removeFirst() }
        cells[key] = value
      }
      if let record = ImportRecordBuilder.record(from: cells, rowNumber: offset + 1) {
        records.append(record)
      }
    }
    return records
  }

  /// Splits CSV text into rows of fields. Works on unicode scalars because Swift treats `\r\n` as one
  /// `Character`, which would hide every Windows or Excel line ending. Blank lines are skipped.
  static func parseRows(_ text: String) throws -> [[String]] {
    var rows: [[String]] = []
    var row: [String] = []
    var field = String.UnicodeScalarView()
    var inQuotes = false
    var fieldStarted = false

    func endField() {
      row.append(String(field))
      field = String.UnicodeScalarView()
      fieldStarted = false
    }
    func endRow() {
      endField()
      if !(row.count == 1 && row[0].isEmpty) { rows.append(row) }
      row = []
    }

    let scalars = Array(text.unicodeScalars)
    var index = 0
    while index < scalars.count {
      let c = scalars[index]
      if inQuotes {
        if c == "\"" {
          if index + 1 < scalars.count, scalars[index + 1] == "\"" {
            field.append("\"")
            index += 1
          } else {
            inQuotes = false
          }
        } else {
          field.append(c)
        }
      } else if c == "\"" && !fieldStarted {
        inQuotes = true
        fieldStarted = true
      } else if c == "," {
        endField()
      } else if c == "\n" {
        endRow()
      } else if c == "\r" {
        if index + 1 < scalars.count, scalars[index + 1] == "\n" { index += 1 }
        endRow()
      } else {
        field.append(c)
        fieldStarted = true
      }
      index += 1
    }
    if inQuotes { throw CSVError.unterminatedQuote }
    if fieldStarted || !row.isEmpty || !field.isEmpty { endRow() }
    return rows
  }
}
