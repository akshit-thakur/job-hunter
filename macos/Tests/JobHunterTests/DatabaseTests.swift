import XCTest

@testable import JobHunter

final class DatabaseTests: XCTestCase {
  func testCreateStatusAndHistoryArePersisted() async throws {
    let db = try makeDatabase()
    let created = try await db.create(
      Application(company: "Acme", roleTitle: "Engineer", status: .saved))
    let firstList = try await db.list()
    XCTAssertEqual(firstList.count, 1)
    try await db.setStatus(id: created.id!, status: .applied)
    let updatedList = try await db.list()
    XCTAssertEqual(updatedList.first?.status, .applied)
    let history = try await db.events(for: created.id!)
    // Newest first, like the legacy timeline.
    XCTAssertEqual(history.map(\.eventType), ["status_changed", "created"])
  }

  func testValidationRejectsEmptyRequiredFields() async throws {
    let db = try makeDatabase()
    do {
      _ = try await db.create(Application(company: "", roleTitle: "x"))
      XCTFail("Expected validation error")
    } catch let error as ValidationError {
      XCTAssertEqual(error, .missingCompanyOrRole)
    }
    let count = try await db.count()
    XCTAssertEqual(count, 0)
  }

  func testBulkStatusUpdateIsAtomicAndCreatesHistory() async throws {
    let db = try makeDatabase()
    let a = try await db.create(Application(company: "A", roleTitle: "R"))
    let b = try await db.create(Application(company: "B", roleTitle: "R"))
    try await db.bulkUpdate(ids: [a.id!, b.id!], status: .applied)
    let records = try await db.list()
    let history = try await db.events(for: a.id!)
    XCTAssertEqual(records.filter { $0.status == .applied }.count, 2)
    XCTAssertEqual(history.first?.eventType, "status_changed")
  }

  func testBulkUpdateWithMissingIDChangesNothing() async throws {
    let db = try makeDatabase()
    let a = try await db.create(Application(company: "A", roleTitle: "R"))
    do {
      try await db.bulkUpdate(ids: [a.id!, 9999], status: .applied)
      XCTFail("Expected a not-found error")
    } catch let error as DatabaseError {
      guard case .notFound = error else { return XCTFail("Wrong error \(error)") }
    }
    let reloaded = try await db.application(id: a.id!)
    XCTAssertEqual(reloaded?.status, .saved)
    let history = try await db.events(for: a.id!)
    XCTAssertEqual(history.map(\.eventType), ["created"])
  }

  func testBulkUpdateAppliesSourceAndWorkModeWithoutStatusEvent() async throws {
    let db = try makeDatabase()
    let a = try await db.create(Application(company: "A", roleTitle: "R"))
    try await db.bulkUpdate(ids: [a.id!], source: .linkedin, workMode: .remote)
    let saved = try await db.application(id: a.id!)
    XCTAssertEqual(saved?.source, .linkedin)
    XCTAssertEqual(saved?.workMode, .remote)
    let history = try await db.events(for: a.id!)
    XCTAssertEqual(history.map(\.eventType), ["created"])
  }

  func testDuplicateIsDraftAndDoesNotPersist() async throws {
    let db = try makeDatabase()
    let original = try await db.create(
      Application(company: "A", roleTitle: "R", jdURL: "https://example.com"))
    let draft = try await db.duplicateDraft(id: original.id!)
    let records = try await db.list()
    XCTAssertNil(draft.id)
    XCTAssertEqual(draft.company, "")
    XCTAssertNil(draft.jdURL)
    XCTAssertEqual(draft.roleTitle, "R")
    XCTAssertEqual(records.count, 1)
  }

  func testManualActivityAndSortArePersisted() async throws {
    let db = try makeDatabase()
    let record = try await db.create(
      Application(
        company: "Acme", roleTitle: "Engineer", status: .applied, appliedDate: "2026-10-25"))
    try await db.addEvent(applicationID: record.id!, type: "interview", note: "Panel interview")
    let history = try await db.events(for: record.id!)
    let sorted = try await db.list(ApplicationFilter(sort: .appliedDate))
    XCTAssertEqual(history.first?.note, "Panel interview")
    XCTAssertEqual(sorted.first?.id, record.id)
  }

  func testAppliedDateSortPutsMissingDatesLast() async throws {
    let db = try makeDatabase()
    _ = try await db.create(Application(company: "Undated", roleTitle: "R"))
    _ = try await db.create(
      Application(company: "Dated", roleTitle: "R", appliedDate: "2026-01-02"))
    let sorted = try await db.list(ApplicationFilter(sort: .appliedDate))
    XCTAssertEqual(sorted.map(\.company), ["Dated", "Undated"])
  }

  func testSearchTreatsPercentAndUnderscoreAsLiterals() async throws {
    let db = try makeDatabase()
    _ = try await db.create(Application(company: "100% Remote Co", roleTitle: "R"))
    _ = try await db.create(Application(company: "Plain Co", roleTitle: "R"))
    let percent = try await db.list(ApplicationFilter(search: "100%"))
    XCTAssertEqual(percent.map(\.company), ["100% Remote Co"])
    let underscore = try await db.list(ApplicationFilter(search: "_lain"))
    XCTAssertTrue(underscore.isEmpty)
  }

  func testSalaryZeroIsDistinctFromMissing() async throws {
    let db = try makeDatabase()
    let saved = try await db.create(
      Application(company: "A", roleTitle: "R", salaryMin: 0, salaryMax: nil))
    XCTAssertEqual(saved.salaryMin, 0)
    XCTAssertNil(saved.salaryMax)
  }

  func testUpdateRejectsStaleRevision() async throws {
    let db = try makeDatabase()
    let first = try await db.create(Application(company: "A", roleTitle: "R"))
    var editA = first
    editA.notes = "from window A"
    var editB = first
    editB.notes = "from window B"
    try await db.update(editA)
    do {
      try await db.update(editB)
      XCTFail("Expected a stale-edit error")
    } catch let error as DatabaseError {
      XCTAssertEqual(error, .staleEdit)
    }
    let stored = try await db.application(id: first.id!)
    XCTAssertEqual(stored?.notes, "from window A")
  }

  func testUpdateLogsStatusChangeOnceAndIgnoresInactivity() async throws {
    let db = try makeDatabase()
    var record = try await db.create(Application(company: "A", roleTitle: "R"))
    record.status = .applied
    record.inactiveAt = "2020-01-01T00:00:00+00:00"  // must not be written by update()
    let saved = try await db.update(record)
    XCTAssertNil(saved.inactiveAt)
    XCTAssertEqual(saved.revision, record.revision + 1)
    var again = saved
    again.notes = "no status change"
    try await db.update(again)
    let history = try await db.events(for: record.id!)
    XCTAssertEqual(history.map(\.eventType), ["note_added", "status_changed", "created"])
    XCTAssertEqual(history[1].metadataJSON, #"{"from_status":"saved","to_status":"applied"}"#)
    XCTAssertEqual(history[1].statusChangeText, "Saved → Applied")
    XCTAssertEqual(history[0].note, "no status change")
  }

  func testIsEmptyCountsInactiveApplications() async throws {
    let db = try makeDatabase()
    let isEmptyAtFirst = try await db.isEmpty()
    XCTAssertTrue(isEmptyAtFirst)
    let created = try await db.create(Application(company: "A", roleTitle: "R"))
    try await db.setInactive(id: created.id!, inactive: true)
    let isEmptyWithInactiveRow = try await db.isEmpty()
    XCTAssertFalse(isEmptyWithInactiveRow, "an inactive application is still data")
  }

  /// Event names and shapes follow the legacy app (`_initial_event_type`, `_status_event_type`).
  func testEventsUseTheLegacyVocabulary() async throws {
    let db = try makeDatabase()
    let applied = try await db.create(
      Application(
        company: "A", roleTitle: "R", status: .applied, appliedDate: "2026-10-01",
        notes: "first"))
    let first = try await db.events(for: applied.id!)
    XCTAssertEqual(first.map(\.eventType), ["applied"])
    XCTAssertEqual(first[0].occurredAt, "2026-10-01")
    XCTAssertEqual(first[0].note, "first")

    try await db.setStatus(id: applied.id!, status: .rejected)
    let afterReject = try await db.events(for: applied.id!)
    XCTAssertEqual(afterReject.first?.eventType, "rejected")
    XCTAssertEqual(afterReject.first?.statusChangeText, "Applied → Rejected")

    try await db.bulkUpdate(ids: [applied.id!], status: .offer)
    let afterOffer = try await db.events(for: applied.id!)
    XCTAssertEqual(afterOffer.first?.eventType, "offer_received")
  }

  @MainActor func testFormsInferAnOtherSourceFromTheURLLikeLegacy() {
    var form = Application(company: "A", roleTitle: "R")
    form.jdURL = "https://www.linkedin.com/jobs/view/1"
    XCTAssertEqual(AppState.inferringSource(form).source, .linkedin)
    form.source = .referral
    XCTAssertEqual(AppState.inferringSource(form).source, .referral, "a chosen source is kept")
    form.source = .other
    form.unrecognized["source"] = "carrier_pigeon"
    XCTAssertEqual(AppState.inferringSource(form).source, .other, "legacy text is not replaced")
  }

  func testSetInactiveIsIdempotentAndRecordsOneEventPerChange() async throws {
    let db = try makeDatabase()
    let record = try await db.create(Application(company: "A", roleTitle: "R"))
    try await db.setInactive(id: record.id!, inactive: true)
    let again = try await db.setInactive(id: record.id!, inactive: true)
    XCTAssertNotNil(again.inactiveAt)
    try await db.setInactive(id: record.id!, inactive: false)
    try await db.setInactive(id: record.id!, inactive: false)
    let history = try await db.events(for: record.id!)
    XCTAssertEqual(history.map(\.eventType), ["reactivated", "deactivated", "created"])
    let visible = try await db.list()
    XCTAssertEqual(visible.count, 1)
  }

  func testInactiveApplicationsAreHiddenUnlessRequested() async throws {
    let db = try makeDatabase()
    let record = try await db.create(Application(company: "A", roleTitle: "R"))
    try await db.setInactive(id: record.id!, inactive: true)
    let hidden = try await db.list()
    XCTAssertTrue(hidden.isEmpty)
    let all = try await db.list(ApplicationFilter(visibility: .all, sort: .recentlyUpdated))
    XCTAssertEqual(all.count, 1)
  }

  func testAddImageStoresRowAndEventTogether() async throws {
    let db = try makeDatabase()
    let record = try await db.create(Application(company: "A", roleTitle: "R"))
    let image = ApplicationImage(
      id: 0, applicationID: record.id!, storedPath: "1/a.png", originalFilename: "a.png",
      contentType: "image/png", sizeBytes: 10, caption: nil, sha256: "abc",
      createdAt: Timestamp.now(), inactiveAt: nil)
    let stored = try await db.addImage(image)
    XCTAssertGreaterThan(stored.id, 0)
    let images = try await db.images(for: record.id!)
    XCTAssertEqual(images.map(\.storedPath), ["1/a.png"])
    let history = try await db.events(for: record.id!)
    XCTAssertEqual(history.first?.eventType, "image_added")
    try await db.setImageInactive(id: stored.id, inactive: true)
    try await db.setImageInactive(id: stored.id, inactive: true)
    let after = try await db.images(for: record.id!)
    XCTAssertNotNil(after.first?.inactiveAt)
  }

  func testDuplicateStoredPathIsRejectedWithoutOrphanEvent() async throws {
    let db = try makeDatabase()
    let record = try await db.create(Application(company: "A", roleTitle: "R"))
    let image = ApplicationImage(
      id: 0, applicationID: record.id!, storedPath: "1/a.png", originalFilename: "a.png",
      contentType: "image/png", sizeBytes: 10, caption: nil, sha256: nil,
      createdAt: Timestamp.now(), inactiveAt: nil)
    try await db.addImage(image)
    do {
      try await db.addImage(image)
      XCTFail("Expected a uniqueness failure")
    } catch {}
    let history = try await db.events(for: record.id!)
    XCTAssertEqual(history.filter { $0.eventType == "image_added" }.count, 1)
  }

  func testTimestampsUseLocalOffsetLikeLegacyRows() {
    let ist = TimeZone(identifier: "Asia/Kolkata")!
    let stamp = Timestamp.now(Date(timeIntervalSince1970: 1_786_855_428), timeZone: ist)
    XCTAssertTrue(stamp.hasSuffix("+05:30"), stamp)
    XCTAssertEqual(stamp.count, 25)
  }
}
