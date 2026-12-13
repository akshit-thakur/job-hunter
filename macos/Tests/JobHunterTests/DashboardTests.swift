import XCTest

@testable import JobHunter

final class DashboardTests: XCTestCase {
  /// A fixed Wednesday in a fixed time zone, so the week never depends on when or where tests run.
  private var calendar: Calendar {
    var calendar = Calendar.mondayFirst
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
  }
  private var wednesday: Date {
    calendar.date(from: DateComponents(year: 2026, month: 10, day: 28, hour: 12))!
  }

  private func add(
    _ db: AppDatabase, _ company: String, status: ApplicationStatus = .applied,
    mode: WorkMode = .remote, source: ApplicationSource = .linkedin, location: String? = "Pune",
    applied: String? = nil
  ) async throws -> Application {
    try await db.create(
      Application(
        company: company, roleTitle: "R", location: location, workMode: mode, source: source,
        status: status, appliedDate: applied))
  }

  func testWeekRunsMondayToSundayInclusive() async throws {
    let db = try makeDatabase()
    _ = try await add(db, "SundayBefore", applied: "2026-10-25")
    _ = try await add(db, "Monday", applied: "2026-10-26")
    _ = try await add(db, "Sunday", applied: "2026-11-01")
    _ = try await add(db, "MondayAfter", applied: "2026-11-02")
    _ = try await add(db, "Undated", applied: nil)
    let metrics = try await db.dashboardMetrics(today: wednesday, calendar: calendar)
    XCTAssertEqual(metrics.weekStart, "2026-10-26")
    XCTAssertEqual(metrics.weekEnd, "2026-11-01")
    XCTAssertEqual(metrics.weeklySubmitted, 2)
    XCTAssertEqual(metrics.total, 5)
  }

  func testSundayBelongsToTheWeekThatEndsOnIt() async throws {
    let db = try makeDatabase()
    let sunday = calendar.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 23))!
    let metrics = try await db.dashboardMetrics(today: sunday, calendar: calendar)
    XCTAssertEqual(metrics.weekStart, "2026-10-26")
    let nextMonday = calendar.date(from: DateComponents(year: 2026, month: 11, day: 2, hour: 0))!
    let next = try await db.dashboardMetrics(today: nextMonday, calendar: calendar)
    XCTAssertEqual(next.weekStart, "2026-11-02")
  }

  func testInactiveAndFreelanceAreLeftOutOfTotalsAndBreakdowns() async throws {
    let db = try makeDatabase()
    _ = try await add(db, "Counted")
    _ = try await add(db, "Freelance", mode: .freelance)
    let hidden = try await add(db, "Inactive")
    try await db.setInactive(id: hidden.id!, inactive: true)
    let metrics = try await db.dashboardMetrics(today: wednesday, calendar: calendar)
    XCTAssertEqual(metrics.total, 1)
    XCTAssertEqual(metrics.statusBreakdown, [CountRow(label: "applied", count: 1)])
    XCTAssertEqual(metrics.workModeBreakdown, [CountRow(label: "remote", count: 1)])
  }

  func testStatusGroupsMatchTheLegacyDefinitions() async throws {
    let db = try makeDatabase()
    for status in ApplicationStatus.allCases {
      _ = try await add(db, status.rawValue, status: status)
    }
    let metrics = try await db.dashboardMetrics(today: wednesday, calendar: calendar)
    XCTAssertEqual(metrics.total, 9)
    XCTAssertEqual(metrics.active, 5, "saved, applied, hr_screen, tech_round, final_round")
    XCTAssertEqual(metrics.interviewing, 3)
    XCTAssertEqual(metrics.applied, 8, "everything except saved")
    XCTAssertEqual(metrics.rejected, 1)
    XCTAssertEqual(metrics.closed, 1)
  }

  func testBreakdownsDropUnknownAndBlankValuesAndSortByCountThenLabel() async throws {
    let db = try makeDatabase()
    _ = try await add(db, "A", mode: .unknown, source: .other, location: nil)
    _ = try await add(db, "B", mode: .remote, source: .linkedin, location: "Pune")
    _ = try await add(db, "C", mode: .remote, source: .naukri, location: "Pune")
    _ = try await add(db, "D", mode: .hybrid, source: .naukri, location: "Delhi")
    _ = try await add(db, "E", mode: .hybrid, source: .naukri, location: "")
    let metrics = try await db.dashboardMetrics(today: wednesday, calendar: calendar)
    XCTAssertEqual(
      metrics.workModeBreakdown,
      [CountRow(label: "hybrid", count: 2), CountRow(label: "remote", count: 2)])
    XCTAssertEqual(
      metrics.sourceBreakdown.first, CountRow(label: "naukri", count: 3))
    XCTAssertTrue(metrics.sourceBreakdown.contains(CountRow(label: "other", count: 1)))
    XCTAssertEqual(
      metrics.locationBreakdown,
      [CountRow(label: "Pune", count: 2), CountRow(label: "Delhi", count: 1)])
  }

  func testWeeklyTargetDefaultsPersistsAndDrivesRemaining() async throws {
    let db = try makeDatabase()
    _ = try await add(db, "A", applied: "2026-10-27")
    var metrics = try await db.dashboardMetrics(today: wednesday, calendar: calendar)
    XCTAssertEqual(metrics.weeklyTarget, 25)
    XCTAssertEqual(metrics.remainingThisWeek, 24)
    try await db.setWeeklyTarget(1)
    metrics = try await db.dashboardMetrics(today: wednesday, calendar: calendar)
    XCTAssertEqual(metrics.weeklyTarget, 1)
    XCTAssertEqual(metrics.remainingThisWeek, 0, "never negative")
    try await db.setWeeklyTarget(40)
    let target = try await db.weeklyTarget()
    XCTAssertEqual(target, 40)
  }

  func testWeeklyTargetRejectsOutOfRangeValues() async throws {
    let db = try makeDatabase()
    for bad in [0, -3, 1001] {
      do {
        try await db.setWeeklyTarget(bad)
        XCTFail("\(bad) should be rejected")
      } catch {}
    }
    let target = try await db.weeklyTarget()
    XCTAssertEqual(target, 25)
  }

  func testRecentIncludesFreelanceButNotClosedOrInactive() async throws {
    let db = try makeDatabase()
    _ = try await add(db, "Open")
    _ = try await add(db, "Freelance", mode: .freelance)
    _ = try await add(db, "Rejected", status: .rejected)
    let gone = try await add(db, "Inactive")
    try await db.setInactive(id: gone.id!, inactive: true)
    let recent = try await db.recentApplications()
    XCTAssertEqual(Set(recent.map(\.company)), ["Open", "Freelance"])
  }

  func testEmptyStoreHasZeroesNotErrors() async throws {
    let db = try makeDatabase()
    let metrics = try await db.dashboardMetrics(today: wednesday, calendar: calendar)
    XCTAssertEqual(metrics.total, 0)
    XCTAssertTrue(metrics.statusBreakdown.isEmpty)
    XCTAssertTrue(metrics.recent.isEmpty)
  }

  func testCreateWithAttachmentCommitsApplicationImageAndEventsTogether() async throws {
    let db = try makeDatabase()
    let image = ApplicationImage(
      id: 0, applicationID: 0, storedPath: "captures/a.png", originalFilename: "a.png",
      contentType: "image/png", sizeBytes: 5, caption: nil, sha256: "abc",
      createdAt: Timestamp.now(), inactiveAt: nil)
    let saved = try await db.create(Application(company: "A", roleTitle: "R"), attachments: [image])
    let images = try await db.images(for: saved.id!)
    XCTAssertEqual(images.map(\.storedPath), ["captures/a.png"])
    XCTAssertEqual(images.first?.applicationID, saved.id)
    let history = try await db.events(for: saved.id!).map(\.eventType)
    XCTAssertEqual(Set(history), ["created", "image_added"])
  }

  func testFailedAttachmentRollsBackTheApplication() async throws {
    let db = try makeDatabase()
    let image = ApplicationImage(
      id: 0, applicationID: 0, storedPath: "captures/dup.png", originalFilename: "d.png",
      contentType: "image/png", sizeBytes: 5, caption: nil, sha256: nil,
      createdAt: Timestamp.now(), inactiveAt: nil)
    _ = try await db.create(Application(company: "First", roleTitle: "R"), attachments: [image])
    do {
      _ = try await db.create(Application(company: "Second", roleTitle: "R"), attachments: [image])
      XCTFail("Expected the duplicate stored path to fail")
    } catch {}
    let names = try await db.list(ApplicationFilter(visibility: .all, sort: .recentlyUpdated)).map(\.company)
    XCTAssertEqual(
      names, ["First"], "the second application must not survive its failed attachment")
  }
}

/// Decision 6: "today" and the dashboard week are India time, as on the website, wherever the Mac is.
final class IndiaTodayTests: XCTestCase {
  private func instant(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

  func testTodayIsTheDayInIndia() {
    // 20:00 UTC is already 01:30 the next day in India; 18:00 UTC is still 23:30 the same day.
    XCTAssertEqual(IndiaTime.today(instant("2026-09-01T20:00:00Z")), "2026-09-02")
    XCTAssertEqual(IndiaTime.today(instant("2026-09-01T18:00:00Z")), "2026-09-01")
    XCTAssertEqual(AppDatabase.today(), IndiaTime.today())
    XCTAssertEqual(DisplayDate.today(), IndiaTime.today())
  }

  func testTheDashboardWeekIsIndiaTime() async throws {
    XCTAssertEqual(Calendar.mondayFirst.timeZone.identifier, "Asia/Kolkata")
    let db = try makeDatabase()
    // Sunday 20:00 UTC is Monday in India, so the week has already turned over.
    let metrics = try await db.dashboardMetrics(today: instant("2026-11-01T20:00:00Z"))
    XCTAssertEqual(metrics.weekStart, "2026-11-02")
    XCTAssertEqual(metrics.weekEnd, "2026-11-08")
  }
}
