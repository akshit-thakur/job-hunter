import Foundation

public enum ApplicationStatus: String, CaseIterable, Codable, Sendable {
  case saved, applied
  case hrScreen = "hr_screen"
  case techRound = "tech_round"
  case finalRound = "final_round"
  case offer, rejected, withdrawn, closed
  public var label: String {
    self == .hrScreen ? "HR Screen" : rawValue.replacingOccurrences(of: "_", with: " ").capitalized
  }
}
public enum WorkMode: String, CaseIterable, Codable, Sendable {
  case remote, hybrid, onsite, freelance, unknown
  public var label: String { rawValue.capitalized }
}
public enum ApplicationSource: String, CaseIterable, Codable, Sendable {
  case linkedin
  case companySite = "company_site"
  case referral
  case jobBoard = "job_board"
  case recruiter, naukri, indeed
  case companyPortal = "company_portal"
  case upwork, network, other
  public var label: String {
    self == .linkedin ? "LinkedIn" : rawValue.replacingOccurrences(of: "_", with: " ").capitalized
  }
}
/// List orders. Raw values are stored in the saved filter, so never change an existing one.
/// They match the web app's sort keys where a web equivalent exists.
public enum ApplicationSort: String, CaseIterable, Codable, Sendable {
  case appliedStatusUpdated = "applied_status_updated"
  case recentlyUpdated = "recently_updated"
  case appliedDate = "applied_date"
  case company, status
  case location = "location_asc"
  public var label: String {
    switch self {
    case .appliedStatusUpdated: "Applied date, then status"
    case .recentlyUpdated: "Recently updated"
    case .appliedDate: "Applied date"
    case .company: "Company"
    case .status: "Status"
    case .location: "Location"
    }
  }
}
/// Which applications the list shows, by inactivity.
public enum ApplicationVisibility: String, CaseIterable, Codable, Sendable {
  case active, inactive, all
  public var label: String {
    switch self {
    case .active: "Active"
    case .inactive: "Inactive"
    case .all: "All"
    }
  }
}

public struct Application: Codable, Identifiable, Equatable, Sendable {
  public var id: Int64?
  public var company: String
  public var roleTitle: String
  public var location: String?
  public var workMode: WorkMode
  public var source: ApplicationSource
  public var jdURL: String?
  public var salaryMin: Double?
  public var salaryMax: Double?
  public var status: ApplicationStatus
  public var jobDescription: String?
  public var appliedDate: String?
  public var notes: String?
  public var createdAt: String?
  public var updatedAt: String?
  public var inactiveAt: String?
  /// Optimistic-concurrency counter, incremented by every database mutation. Not part of import/export.
  public var revision: Int = 0
  /// Stored text the app has no name for, keyed by column (`status`, `source`, `work_mode`). The enum
  /// fields then hold a fallback for display, and saving keeps this original text unless the user picks
  /// a different value. Legacy data can contain such values; new input never does.
  public var unrecognized: [String: String] = [:]
  private enum CodingKeys: String, CodingKey {
    case id, company, roleTitle, location, workMode, source, jdURL, salaryMin, salaryMax, status
    case jobDescription, appliedDate, notes, createdAt, updatedAt, inactiveAt
  }
  public init(
    id: Int64? = nil, company: String, roleTitle: String, location: String? = nil,
    workMode: WorkMode = .unknown, source: ApplicationSource = .other, jdURL: String? = nil,
    salaryMin: Double? = nil, salaryMax: Double? = nil, status: ApplicationStatus = .saved,
    jobDescription: String? = nil, appliedDate: String? = nil, notes: String? = nil,
    createdAt: String? = nil, updatedAt: String? = nil, inactiveAt: String? = nil,
    revision: Int = 0
  ) {
    self.id = id
    self.company = company
    self.roleTitle = roleTitle
    self.location = location
    self.workMode = workMode
    self.source = source
    self.jdURL = jdURL
    self.salaryMin = salaryMin
    self.salaryMax = salaryMax
    self.status = status
    self.jobDescription = jobDescription
    self.appliedDate = appliedDate
    self.notes = notes
    self.createdAt = createdAt
    self.updatedAt = updatedAt
    self.inactiveAt = inactiveAt
    self.revision = revision
  }
}
public struct ApplicationEvent: Identifiable, Equatable, Sendable {
  public let id: Int64
  public let applicationID: Int64
  public let eventType: String
  public let occurredAt: String
  public let note: String?
  public let metadataJSON: String?
  public let createdAt: String

  /// "Applied → Closed" for status events, which keep the change in `metadata_json` (legacy shape).
  public var statusChangeText: String? {
    guard let data = metadataJSON?.data(using: .utf8),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let new = object["to_status"] as? String
    else { return nil }
    func name(_ raw: String) -> String { ApplicationStatus(rawValue: raw)?.label ?? raw }
    guard let old = object["from_status"] as? String else { return "Now \(name(new))" }
    return "\(name(old)) → \(name(new))"
  }
}
public struct ApplicationImage: Identifiable, Codable, Equatable, Sendable {
  public let id: Int64
  public let applicationID: Int64
  /// Path relative to the Attachments folder, e.g. `12/3f2a….png`.
  public let storedPath: String
  public let originalFilename: String
  public let contentType: String
  public let sizeBytes: Int
  public let caption: String?
  /// `nil` for images that were attached before native hashing existed (legacy rows).
  public let sha256: String?
  public let createdAt: String
  public var inactiveAt: String?
}
public struct CountRow: Identifiable, Equatable, Sendable {
  public let label: String
  public let count: Int
  public var id: String { label }
}

/// Dashboard numbers. They follow the legacy rules: inactive and freelance applications are excluded,
/// breakdowns leave out blank and "unknown" values, and the week runs Monday to Sunday.
public struct DashboardMetrics: Sendable, Equatable {
  public var total = 0
  /// Anything not offer, rejected, withdrawn or closed.
  public var active = 0
  /// HR screen, technical round and final round.
  public var interviewing = 0
  /// Anything past "saved", i.e. an application that was actually submitted or progressed.
  public var applied = 0
  public var rejected = 0
  public var closed = 0
  public var weeklySubmitted = 0
  public var weeklyTarget = AppDatabase.defaultWeeklyTarget
  public var weekStart = ""
  public var weekEnd = ""
  public var statusBreakdown: [CountRow] = []
  public var sourceBreakdown: [CountRow] = []
  public var workModeBreakdown: [CountRow] = []
  public var locationBreakdown: [CountRow] = []
  public var recent: [Application] = []
  public var remainingThisWeek: Int { max(weeklyTarget - weeklySubmitted, 0) }
}
public struct ApplicationFilter: Sendable, Equatable, Codable {
  public var search = ""
  public var status: ApplicationStatus?
  public var source: ApplicationSource?
  public var workMode: WorkMode?
  public var visibility: ApplicationVisibility = .active
  public var sort: ApplicationSort = .appliedStatusUpdated
  public init(
    search: String = "", status: ApplicationStatus? = nil, source: ApplicationSource? = nil,
    workMode: WorkMode? = nil, visibility: ApplicationVisibility = .active,
    sort: ApplicationSort = .appliedStatusUpdated
  ) {
    self.search = search
    self.status = status
    self.source = source
    self.workMode = workMode
    self.visibility = visibility
    self.sort = sort
  }

  private enum CodingKeys: String, CodingKey {
    case search, status, source, workMode, visibility, sort
  }

  /// Lenient: a missing or unknown stored value falls back to its default instead of failing, so a
  /// saved filter from another version never blocks the list.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    func value<T: Decodable>(_ key: CodingKeys, _ type: T.Type) -> T? {
      (try? container.decodeIfPresent(type, forKey: key)) ?? nil
    }
    self.init(
      search: value(.search, String.self) ?? "",
      status: value(.status, ApplicationStatus.self),
      source: value(.source, ApplicationSource.self),
      workMode: value(.workMode, WorkMode.self),
      visibility: value(.visibility, ApplicationVisibility.self) ?? .active,
      sort: value(.sort, ApplicationSort.self) ?? .appliedStatusUpdated)
  }
}
