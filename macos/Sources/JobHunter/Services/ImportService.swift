import Foundation

/// Pure import planning. Nothing here touches the database: `preview` compares parsed rows with the
/// stored applications, and the user's choices decide exactly what `commitChanges` returns.
public enum ImportService {
  /// `today` is the date a status change past Saved puts into a blank applied date; India time when
  /// `nil`.
  public static func preview(
    _ records: [ImportRecord], existing: [Application], today: String? = nil
  ) -> [ImportCandidate] {
    let today = today ?? AppDatabase.today()
    var claimedTargets: [Int64: Int] = [:]
    /// New applications by company and role, so a file cannot create the same one twice.
    var claimedNew: [String: Int] = [:]
    return records.map { record in
      var record = record
      var issue = record.problems.isEmpty ? nil : record.problems.joined(separator: " ")
      var target: Application?

      if issue == nil { (target, issue) = resolveTarget(of: record, in: existing) }
      if issue == nil, let id = target?.id {
        if let firstRow = claimedTargets[id] {
          issue = "Row \(firstRow) in this file already targets the same application."
        } else {
          claimedTargets[id] = record.rowNumber
        }
      }
      if issue == nil, target == nil, record.provided.contains(.company),
        record.provided.contains(.roleTitle)
      {
        let key = [record.application.company, record.application.roleTitle]
          .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
          .joined(separator: "\u{1F}")
        if let firstRow = claimedNew[key] {
          issue = "Row \(firstRow) in this file already has the same company and role."
        } else {
          claimedNew[key] = record.rowNumber
        }
      }

      if issue == nil, let target { record = fillingAppliedDate(record, on: target, today: today) }
      let changes = target.map { fieldChanges(for: record, against: $0) } ?? []
      let candidate = ImportCandidate(
        record: record, existing: target, issue: issue, changes: changes, selected: true)
      if issue == nil {
        do { try validate(candidate.result, keepingDate: target?.appliedDate) } catch {
          return blocked(record, target, error.localizedDescription)
        }
      }
      var final = candidate
      final.selected = candidate.isSelectable
      return final
    }
  }

  /// The writes for every selected, committable candidate. `errors` counts rows blocked by a problem;
  /// `skipped` counts the other rows left out (deselected or unchanged).
  public static func approvedChanges(from candidates: [ImportCandidate]) -> (
    changes: [ImportChange], skipped: Int, errors: Int
  ) {
    // An update whose every change was declined would only bump the revision and updated_at.
    let approved = candidates.filter {
      $0.selected && $0.isSelectable && ($0.existing == nil || !$0.applicableChanges.isEmpty)
    }
    let changes = approved.map {
      ImportChange(application: $0.result, isNew: $0.existing == nil)
    }
    let errors = candidates.filter { $0.kind == .blocked }.count
    return (changes, candidates.count - approved.count - errors, errors)
  }

  // MARK: Matching

  /// Legacy identity rules: an explicit id must exist and agree with company and role; otherwise
  /// company and role match case-insensitively, and more than one match is ambiguous, never guessed.
  private static func resolveTarget(of record: ImportRecord, in existing: [Application]) -> (
    Application?, String?
  ) {
    let company = record.provided.contains(.company) ? record.application.company : nil
    let role = record.provided.contains(.roleTitle) ? record.application.roleTitle : nil

    if let id = record.explicitID {
      guard let match = existing.first(where: { $0.id == id }) else {
        return (nil, "id \(id) does not exist in this store.")
      }
      if let company, !same(company, match.company) {
        return (nil, "id \(id) belongs to \"\(match.company)\", not \"\(company)\".")
      }
      if let role, !same(role, match.roleTitle) {
        return (nil, "id \(id) belongs to \"\(match.roleTitle)\", not \"\(role)\".")
      }
      return (match, nil)
    }
    guard let company, let role else { return (nil, nil) }
    let matches = existing.filter { same($0.company, company) && same($0.roleTitle, role) }
    if matches.count > 1 {
      return (
        nil,
        "Ambiguous: \(matches.count) existing applications have this company and role."
      )
    }
    return (matches.first, nil)
  }

  private static func same(_ a: String, _ b: String) -> Bool {
    a.trimmingCharacters(in: .whitespacesAndNewlines)
      .caseInsensitiveCompare(b.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
  }

  private static func blocked(_ record: ImportRecord, _ target: Application?, _ message: String)
    -> ImportCandidate
  {
    ImportCandidate(record: record, existing: target, issue: message, changes: [], selected: false)
  }

  // MARK: Merging

  /// The rule every status change follows: moving an existing application past Saved fills a blank
  /// applied date with today. Done here rather than only at commit so the review shows it, tied to the
  /// status change. Rows the import creates are left as the file has them.
  private static func fillingAppliedDate(
    _ record: ImportRecord, on existing: Application, today: String
  ) -> ImportRecord {
    guard record.provided.contains(.status), record.application.status != existing.status,
      AppDatabase.countsAsApplied(record.application.status),
      ImportField.appliedDate.text(in: record.application) == nil,
      ImportField.appliedDate.text(in: existing) == nil
    else { return record }
    var filled = record
    filled.application.appliedDate = today
    filled.provided.insert(.appliedDate)
    filled.inferred[.appliedDate] = "Today, because the status moves past Saved"
    return filled
  }

  /// The field an inferred value was derived from, so it falls when that change is declined.
  private static func inferredFrom(_ field: ImportField) -> ImportField {
    field == .appliedDate ? .status : .jdURL
  }

  /// Only fields the file supplied can change a record. Blank cells never clear anything.
  private static func fieldChanges(for record: ImportRecord, against existing: Application)
    -> [FieldChange]
  {
    var changes: [FieldChange] = []
    for field in ImportField.allCases where record.provided.contains(field) {
      guard let new = field.text(in: record.application) else { continue }
      let old = field.text(in: existing)
      if old == new { continue }
      changes.append(
        FieldChange(
          field: field, old: old, new: new, needsApproval: field.isPopulated(in: existing),
          dependsOn: record.inferred[field] != nil ? inferredFrom(field) : nil,
          note: record.inferred[field]))
    }
    return changes
  }
}
