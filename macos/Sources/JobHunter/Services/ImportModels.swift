import Foundation

/// An application field an import may supply. Identity and bookkeeping columns are not importable.
public enum ImportField: String, CaseIterable, Sendable, Hashable {
  case company
  case roleTitle = "role_title"
  case location
  case workMode = "work_mode"
  case source
  case jdURL = "jd_url"
  case salaryMin = "salary_min"
  case salaryMax = "salary_max"
  case status
  case jobDescription = "job_description"
  case appliedDate = "applied_date"
  case notes

  public var label: String {
    switch self {
    case .company: "Company"
    case .roleTitle: "Role"
    case .location: "Location"
    case .workMode: "Work mode"
    case .source: "Source"
    case .jdURL: "Job URL"
    case .salaryMin: "Salary min"
    case .salaryMax: "Salary max"
    case .status: "Status"
    case .jobDescription: "Job description"
    case .appliedDate: "Applied date"
    case .notes: "Notes"
    }
  }

  /// The value as shown in a review and compared between records. Blank text reads as `nil`.
  public func text(in application: Application) -> String? {
    func trimmed(_ value: String?) -> String? {
      guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty
      else { return nil }
      return value
    }
    switch self {
    case .company: return trimmed(application.company)
    case .roleTitle: return trimmed(application.roleTitle)
    case .location: return trimmed(application.location)
    case .workMode: return application.workMode.rawValue
    case .source: return application.source.rawValue
    case .jdURL: return trimmed(application.jdURL)
    case .salaryMin: return application.salaryMin.map(formatNumber)
    case .salaryMax: return application.salaryMax.map(formatNumber)
    case .status: return application.status.rawValue
    case .jobDescription: return trimmed(application.jobDescription)
    case .appliedDate: return trimmed(application.appliedDate)
    case .notes: return trimmed(application.notes)
    }
  }

  /// Whether the stored value counts as real data that an import must not overwrite unasked.
  /// The placeholders `unknown` and `other` carry no information, so filling them is not an overwrite.
  public func isPopulated(in application: Application) -> Bool {
    switch self {
    case .workMode: return application.workMode != .unknown
    case .source: return application.source != .other
    default: return text(in: application) != nil
    }
  }

  func copy(from source: Application, to target: inout Application) {
    switch self {
    case .company: target.company = source.company
    case .roleTitle: target.roleTitle = source.roleTitle
    case .location: target.location = source.location
    case .workMode: target.workMode = source.workMode
    case .source: target.source = source.source
    case .jdURL: target.jdURL = source.jdURL
    case .salaryMin: target.salaryMin = source.salaryMin
    case .salaryMax: target.salaryMax = source.salaryMax
    case .status: target.status = source.status
    case .jobDescription: target.jobDescription = source.jobDescription
    case .appliedDate: target.appliedDate = source.appliedDate
    case .notes: target.notes = source.notes
    }
  }
}

/// Whole numbers print without a trailing `.0` so exports and reviews read naturally.
func formatNumber(_ value: Double) -> String {
  value.isFinite && value == value.rounded() && abs(value) < 1e15
    ? String(Int64(value)) : String(value)
}

/// One row from an import file after parsing and normalising aliases.
public struct ImportRecord: Sendable, Equatable {
  /// Values for every field, with defaults for fields the file did not supply.
  public var application: Application
  public var explicitID: Int64?
  /// Fields the file actually supplied, or that were inferred. Only these may change an existing record.
  public var provided: Set<ImportField>
  /// Fields whose value was derived rather than read, with the reason shown in the review.
  public var inferred: [ImportField: String]
  /// Reasons this row cannot be imported, e.g. an unrecognised status.
  public var problems: [String]
  public var rowNumber: Int
}

/// One proposed field change on an existing record.
public struct FieldChange: Sendable, Equatable, Identifiable {
  public var id: ImportField { field }
  public let field: ImportField
  public let old: String?
  public let new: String
  /// True when the record already holds a real value, so the user must approve replacing it.
  public let needsApproval: Bool
  /// Set for derived values that are only valid together with another field (source follows URL).
  public let dependsOn: ImportField?
  public let note: String?
}

public struct ImportCandidate: Identifiable, Sendable, Equatable {
  public enum Kind: Sendable { case create, update, unchanged, blocked }

  public let id = UUID()
  public let record: ImportRecord
  public let existing: Application?
  /// A blocking problem. Candidates with an issue can never be committed.
  public let issue: String?
  public let changes: [FieldChange]
  public var selected: Bool
  public var replaceFields: Set<ImportField> = []

  public var kind: Kind {
    if issue != nil { return .blocked }
    if existing == nil { return .create }
    return changes.isEmpty ? .unchanged : .update
  }

  public var isSelectable: Bool { kind == .create || kind == .update }

  /// The record exactly as it will be stored if this candidate is committed with the current choices.
  public var result: Application {
    guard var merged = existing else { return record.application }
    for change in applicableChanges { change.field.copy(from: record.application, to: &merged) }
    return merged
  }

  public var applicableChanges: [FieldChange] {
    changes.filter { change in
      if change.needsApproval && !replaceFields.contains(change.field) { return false }
      // A derived value (source from URL) must not stand when the input it came from was declined.
      if let parent = change.dependsOn,
        let parentChange = changes.first(where: { $0.field == parent }),
        parentChange.needsApproval, !replaceFields.contains(parent)
      {
        return false
      }
      return true
    }
  }
}

/// One approved write, ready for `AppDatabase.commitImport`.
public struct ImportChange: Sendable {
  public let application: Application
  public let isNew: Bool
  public init(application: Application, isNew: Bool) {
    self.application = application
    self.isNew = isNew
  }
}

public struct ImportReport: Sendable, Equatable, Codable {
  public var created = 0
  public var updated = 0
  public var skipped = 0
  public var errors = 0
  public init(created: Int = 0, updated: Int = 0, skipped: Int = 0, errors: Int = 0) {
    self.created = created
    self.updated = updated
    self.skipped = skipped
    self.errors = errors
  }
}
