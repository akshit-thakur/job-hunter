import Foundation

public enum JSONImportError: LocalizedError, Equatable {
  case invalid(String)
  case unsupportedShape
  public var errorDescription: String? {
    switch self {
    case .invalid(let detail): "The JSON could not be read: \(detail)"
    case .unsupportedShape: "JSON import expects an object or an array of objects."
    }
  }
}

/// Reads the scraper-shaped JSON the legacy importer accepted, and also objects that use the CSV column
/// names (so a record exported as JSON by other tools still imports).
public enum ApplicationJSON {
  public static func parse(_ data: Data) throws -> [ImportRecord] {
    let payload: Any
    do {
      payload = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    } catch {
      throw JSONImportError.invalid(error.localizedDescription)
    }
    let items: [Any]
    if let object = payload as? [String: Any] {
      items = [object]
    } else if let array = payload as? [Any] {
      items = array
    } else {
      throw JSONImportError.unsupportedShape
    }
    var records: [ImportRecord] = []
    for (offset, item) in items.enumerated() {
      guard let object = item as? [String: Any] else {
        throw JSONImportError.invalid("item \(offset + 1) is not an object.")
      }
      if let record = ImportRecordBuilder.record(
        from: cells(from: object), rowNumber: offset + 1)
      {
        records.append(record)
      }
    }
    return records
  }

  private static func text(_ value: Any?) -> String? {
    switch value {
    case let string as String: return ImportRecordBuilder.clean(string)
    case let number as NSNumber:
      if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
      return formatNumber(number.doubleValue)
    default: return nil
    }
  }

  private static func cells(from item: [String: Any]) -> [String: String] {
    let isScraperShape =
      item["role_title"] == nil && item["role"] == nil
      && (["title", "job_url", "job_id", "scraped_at", "timestamp", "work_type"].contains {
        item[$0] != nil
      })
    var cells: [String: String] = [:]
    if !isScraperShape {
      for (key, value) in item {
        if let value = text(value) { cells[ImportRecordBuilder.canonicalKey(key)] = value }
      }
      return cells
    }

    let (roleFromTitle, companyFromTitle) = splitTitle(text(item["title"]))
    cells["company"] = text(item["company"]) ?? companyFromTitle
    cells["role_title"] = roleFromTitle
    cells["location"] = text(item["location"])
    cells["work_mode"] = workMode(item)
    cells["status"] = status(item)
    cells["applied_date"] = text(item["applied_date"])
    cells["jd_url"] = text(item["job_url"]) ?? text(item["url"])
    cells["source"] = text(item["source"])
    cells["job_description"] = text(item["job_description"]) ?? text(item["description"])
    let noteParts = [
      ("Job ID", "job_id"), ("Original status", "status"), ("Timestamp", "timestamp"),
      ("Scraped at", "scraped_at"),
    ].compactMap { label, key in text(item[key]).map { "\(label): \($0)" } }
    if !noteParts.isEmpty { cells["notes"] = noteParts.joined(separator: "\n") }
    return cells.compactMapValues { $0 }
  }

  /// Legacy `split_import_title`: "Role | Company", "Role - Company", "Role at Company", "Role @ Company".
  static func splitTitle(_ title: String?) -> (role: String?, company: String?) {
    guard let title = ImportRecordBuilder.clean(title) else { return (nil, nil) }
    for separator in [" | ", " - ", " at ", " @ "] where title.contains(separator) {
      let parts = title.components(separatedBy: separator)
        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
      if parts.count >= 2 { return (parts.first, parts.last) }
    }
    return (title, nil)
  }

  private static func status(_ item: [String: Any]) -> String? {
    guard let raw = text(item["status"]) else {
      if text(item["applied_date"]) != nil { return "applied" }
      if let stamp = text(item["timestamp"]), stamp.lowercased().hasPrefix("applied") {
        return "applied"
      }
      return nil
    }
    let lowered = raw.lowercased()
    if ApplicationStatus(rawValue: lowered) != nil { return lowered }
    if lowered.contains("reject") { return "rejected" }
    if lowered.contains("withdraw") { return "withdrawn" }
    if lowered.contains("offer") { return "offer" }
    if lowered.contains("interview") { return "hr_screen" }
    if lowered.contains("no longer accepting") || lowered.contains("closed") { return "closed" }
    if lowered.contains("applied") { return "applied" }
    // Keep an explicit but unsupported value so the review flags it instead of silently changing it.
    return raw
  }

  private static func workMode(_ item: [String: Any]) -> String? {
    guard let raw = text(item["work_type"]) ?? text(item["work_mode"]) else { return nil }
    let lowered = raw.lowercased()
    return WorkMode.allCases.map(\.rawValue).first { lowered.contains($0) }
  }
}
