import XCTest

@testable import JobHunter

final class ImportTests: XCTestCase {
  private func records(_ csv: String) throws -> [ImportRecord] {
    try ApplicationCSV.parse(Data(csv.utf8))
  }

  private func app(
    _ id: Int64, _ company: String, _ role: String, revision: Int = 0,
    _ configure: (inout Application) -> Void = { _ in }
  )
    -> Application
  {
    var a = Application(id: id, company: company, roleTitle: role, revision: revision)
    configure(&a)
    return a
  }

  // MARK: Matching

  func testNewRowsAreCreatesAndCaseInsensitiveMatchesAreUpdates() throws {
    let existing = [app(1, "Acme", "Engineer") { $0.location = "Pune" }]
    let candidates = ImportService.preview(
      try records("company,role_title,location\nacme,ENGINEER,Delhi\nGlobex,Dev,\n"),
      existing: existing)
    XCTAssertEqual(candidates.map(\.kind), [.update, .create])
    XCTAssertEqual(candidates[0].existing?.id, 1)
  }

  func testAmbiguousMatchesAreBlockedNotGuessed() throws {
    let existing = [app(1, "Acme", "Engineer"), app(2, "ACME", "engineer")]
    let candidate = try XCTUnwrap(
      ImportService.preview(try records("company,role_title\nAcme,Engineer\n"), existing: existing)
        .first)
    XCTAssertEqual(candidate.kind, .blocked)
    XCTAssertTrue(candidate.issue?.contains("Ambiguous") == true)
    XCTAssertFalse(candidate.selected)
  }

  func testTwoRowsTargetingTheSameApplicationBlockTheSecond() throws {
    let existing = [app(1, "Acme", "Engineer")]
    let candidates = ImportService.preview(
      try records("company,role_title,notes\nAcme,Engineer,first\nacme,engineer,second\n"),
      existing: existing)
    XCTAssertEqual(candidates.map(\.kind), [.update, .blocked])
    XCTAssertTrue(candidates[1].issue?.contains("Row 1") == true)
  }

  func testTwoNewRowsWithTheSameCompanyAndRoleBlockTheSecond() throws {
    let candidates = ImportService.preview(
      try records("company,role_title\nAcme,Engineer\n acme , ENGINEER\nAcme,Designer\n"),
      existing: [])
    XCTAssertEqual(candidates.map(\.kind), [.create, .blocked, .create])
    XCTAssertEqual(candidates[1].issue, "Row 1 in this file already has the same company and role.")
  }

  func testInactiveAtMustBeADateOrTimestamp() throws {
    let candidates = ImportService.preview(
      try records(
        "company,role_title,inactive_at\nA,R,2026-10-14T21:15:15+05:30\nB,R,2026-10-14\n"
          + "C,R,2026-10-14T15:45:15.250Z\nD,R,false\n"),
      existing: [])
    XCTAssertEqual(candidates.map(\.kind), [.create, .create, .create, .blocked])
    XCTAssertEqual(candidates[0].result.inactiveAt, "2026-10-14T21:15:15+05:30")
    XCTAssertTrue(candidates[3].issue?.contains("inactive_at") == true)
  }

  func testAnUpdateWithEveryChangeDeclinedIsSkippedNotWritten() throws {
    let existing = [app(1, "Acme", "Engineer") { $0.location = "Pune" }]
    let candidates = ImportService.preview(
      try records("company,role_title,location\nAcme,Engineer,Delhi\n"), existing: existing)
    XCTAssertEqual(candidates.map(\.kind), [.update])  // the location change needs approval
    let (changes, skipped, errors) = ImportService.approvedChanges(from: candidates)
    XCTAssertTrue(changes.isEmpty)
    XCTAssertEqual(skipped, 1)
    XCTAssertEqual(errors, 0)
  }

  func testExplicitIDMustExistAndAgreeWithCompanyAndRole() throws {
    let existing = [app(1, "Acme", "Engineer")]
    let missing = ImportService.preview(
      try records("id,company,role_title\n99,Acme,Engineer\n"), existing: existing)
    XCTAssertEqual(missing.first?.kind, .blocked)
    let wrongCompany = ImportService.preview(
      try records("id,company,role_title\n1,Globex,Engineer\n"), existing: existing)
    XCTAssertEqual(wrongCompany.first?.kind, .blocked)
    let wrongRoleViaAlias = ImportService.preview(
      try records("id,company,title\n1,Acme,Janitor\n"), existing: existing)
    XCTAssertEqual(wrongRoleViaAlias.first?.kind, .blocked)
    let fine = ImportService.preview(
      try records("id,company,role_title,notes\n1,acme,engineer,hello\n"), existing: existing)
    XCTAssertEqual(fine.first?.kind, .update)
  }

  func testRowsThatFailValidationAreBlocked() throws {
    let candidates = ImportService.preview(
      try records("company,role_title,applied_date\nAcme,Dev,31/12/2026\n,Dev,\n"), existing: [])
    XCTAssertEqual(candidates.map(\.kind), [.blocked, .blocked])
    XCTAssertTrue(candidates.allSatisfy { !$0.selected && !$0.isSelectable })
  }

  func testRowWithAProblemCanNeverBeApproved() throws {
    var candidates = ImportService.preview(
      try records("company,role_title,status\nAcme,Dev,Ghosted\n"), existing: [])
    candidates[0].selected = true  // even if forced on
    let (changes, skipped, errors) = ImportService.approvedChanges(from: candidates)
    XCTAssertTrue(changes.isEmpty)
    XCTAssertEqual(skipped, 0)
    XCTAssertEqual(errors, 1)
  }

  func testApprovedChangesCountBlockedRowsAsErrorsNotSkips() async throws {
    let db = try makeDatabase()
    var candidates = ImportService.preview(
      try records("company,role_title,status\nAcme,Dev,Ghosted\nGlobex,Ops,\nInitech,QA,\n"),
      existing: [])
    candidates[2].selected = false
    let (changes, skipped, errors) = ImportService.approvedChanges(from: candidates)
    XCTAssertEqual(changes.count, 1)
    XCTAssertEqual(skipped, 1)
    XCTAssertEqual(errors, 1)
    let report = try await db.commitImport(
      changes, skipped: skipped, errors: errors, token: "errors")
    XCTAssertEqual(report, ImportReport(created: 1, updated: 0, skipped: 1, errors: 1))
  }

  // MARK: Merging

  func testBlankCellsNeverClearStoredValues() throws {
    let existing = [
      app(1, "Acme", "Engineer") {
        $0.location = "Pune"
        $0.notes = "keep me"
      }
    ]
    let candidate = try XCTUnwrap(
      ImportService.preview(
        try records("company,role_title,location,notes\nAcme,Engineer,,\n"), existing: existing
      ).first)
    XCTAssertEqual(candidate.kind, .unchanged)
    XCTAssertEqual(candidate.result.location, "Pune")
    XCTAssertEqual(candidate.result.notes, "keep me")
  }

  func testPopulatedValuesNeedApprovalAndEmptyOnesFillAutomatically() throws {
    let existing = [app(1, "Acme", "Engineer") { $0.location = "Pune" }]
    var candidate = try XCTUnwrap(
      ImportService.preview(
        try records("company,role_title,location,notes\nAcme,Engineer,Delhi,new note\n"),
        existing: existing
      ).first)
    XCTAssertEqual(candidate.result.location, "Pune", "unapproved overwrite must not apply")
    XCTAssertEqual(candidate.result.notes, "new note", "filling an empty field needs no approval")
    let location = try XCTUnwrap(candidate.changes.first { $0.field == .location })
    XCTAssertTrue(location.needsApproval)
    candidate.replaceFields.insert(.location)
    XCTAssertEqual(candidate.result.location, "Delhi")
  }

  func testPlaceholderEnumsCountAsEmpty() throws {
    let existing = [app(1, "Acme", "Engineer")]  // workMode unknown, source other
    let candidate = try XCTUnwrap(
      ImportService.preview(
        try records("company,role_title,work_mode,source\nAcme,Engineer,remote,referral\n"),
        existing: existing
      ).first)
    XCTAssertEqual(candidate.result.workMode, .remote)
    XCTAssertEqual(candidate.result.source, .referral)
    XCTAssertTrue(candidate.changes.allSatisfy { !$0.needsApproval })
  }

  func testRealStatusIsNotOverwrittenWithoutApproval() throws {
    let existing = [app(1, "Acme", "Engineer") { $0.status = .offer }]
    let candidate = try XCTUnwrap(
      ImportService.preview(
        try records("company,role_title,status\nAcme,Engineer,rejected\n"), existing: existing
      ).first)
    XCTAssertEqual(candidate.result.status, .offer)
  }

  func testInferredSourceFollowsItsURLWhenTheURLChangeIsDeclined() throws {
    // Legacy defect F03: source inferred from a URL the user declined must not survive.
    let existing = [app(1, "Acme", "Engineer") { $0.jdURL = "https://acme.test/old" }]
    var candidate = try XCTUnwrap(
      ImportService.preview(
        try records("company,role_title,url\nAcme,Engineer,https://linkedin.com/jobs/5\n"),
        existing: existing
      ).first)
    XCTAssertEqual(candidate.result.jdURL, "https://acme.test/old")
    XCTAssertEqual(candidate.result.source, .other, "source must not follow a declined URL")
    candidate.replaceFields.insert(.jdURL)
    XCTAssertEqual(candidate.result.jdURL, "https://linkedin.com/jobs/5")
    XCTAssertEqual(candidate.result.source, .linkedin)
  }

  func testIdenticalValuesProduceNoChange() throws {
    let existing = [
      app(1, "Acme", "Engineer") {
        $0.status = .applied
        $0.salaryMin = 100
      }
    ]
    let candidate = try XCTUnwrap(
      ImportService.preview(
        try records("company,role_title,status,salary_min\nAcme,Engineer,applied,100\n"),
        existing: existing
      ).first)
    XCTAssertEqual(candidate.kind, .unchanged)
    XCTAssertFalse(candidate.isSelectable)
    XCTAssertFalse(candidate.selected)
  }

  func testApprovedChangesCarryThePreviewedRevisionAndCountSkips() throws {
    let existing = [app(1, "Acme", "Engineer", revision: 4)]
    var candidates = ImportService.preview(
      try records("company,role_title,notes\nAcme,Engineer,hi\nGlobex,Dev,\nInitech,Ops,\n"),
      existing: existing)
    candidates[2].selected = false
    let (changes, skipped, _) = ImportService.approvedChanges(from: candidates)
    XCTAssertEqual(changes.map(\.isNew), [false, true])
    XCTAssertEqual(changes[0].application.revision, 4)
    XCTAssertEqual(skipped, 1)
  }

  // MARK: Commit

  func testCommitCreatesAndUpdatesInOneTransactionAndRecordsTheOperation() async throws {
    let db = try makeDatabase()
    let existing = try await db.create(Application(company: "Acme", roleTitle: "Engineer"))
    let list = try await db.list(ApplicationFilter(visibility: .all, sort: .recentlyUpdated))
    var candidates = ImportService.preview(
      try records(
        "company,role_title,notes,status\nAcme,Engineer,imported,applied\nGlobex,Dev,,\n"),
      existing: list)
    // "saved" is a real status, so replacing it is only applied once the user approves it.
    candidates[0].replaceFields.insert(.status)
    let (changes, skipped, _) = ImportService.approvedChanges(from: candidates)
    let report = try await db.commitImport(changes, skipped: skipped, token: "t1")
    XCTAssertEqual(report, ImportReport(created: 1, updated: 1, skipped: 0, errors: 0))

    let all = try await db.list()
    XCTAssertEqual(Set(all.map(\.company)), ["Acme", "Globex"])
    let updated = try await db.application(id: existing.id!)
    XCTAssertEqual(updated?.notes, "imported")
    XCTAssertEqual(updated?.status, .applied)
    let history = try await db.events(for: existing.id!)
    XCTAssertEqual(history.map(\.eventType), ["note_added", "status_changed", "created"])
  }

  func testCommittingTheSameTokenTwiceCreatesNothingTheSecondTime() async throws {
    let db = try makeDatabase()
    let candidates = ImportService.preview(
      try records("company,role_title\nGlobex,Dev\n"), existing: [])
    let (changes, skipped, _) = ImportService.approvedChanges(from: candidates)
    _ = try await db.commitImport(changes, skipped: skipped, token: "same")
    do {
      _ = try await db.commitImport(changes, skipped: skipped, token: "same")
      XCTFail("Expected duplicateImport")
    } catch let error as DatabaseError {
      XCTAssertEqual(error, .duplicateImport)
    }
    let count = try await db.list().count
    XCTAssertEqual(count, 1)
  }

  func testAFailureMidwayRollsBackEveryRowAndLeavesNoOperationRecord() async throws {
    let db = try makeDatabase()
    let good = ImportChange(application: Application(company: "Good", roleTitle: "R"), isNew: true)
    let bad = ImportChange(application: Application(company: "", roleTitle: "R"), isNew: true)
    do {
      _ = try await db.commitImport([good, bad], skipped: 0, token: "t")
      XCTFail("Expected a validation failure")
    } catch {}
    let count = try await db.list().count
    XCTAssertEqual(count, 0)
    // The token was not consumed, so a corrected retry is allowed.
    let report = try await db.commitImport([good], skipped: 0, token: "t")
    XCTAssertEqual(report.created, 1)
  }

  func testARecordEditedAfterThePreviewAbortsTheWholeImport() async throws {
    let db = try makeDatabase()
    let record = try await db.create(Application(company: "Acme", roleTitle: "Engineer"))
    let list = try await db.list()
    let candidates = ImportService.preview(
      try records("company,role_title,notes\nAcme,Engineer,imported\nGlobex,Dev,\n"), existing: list
    )
    let (changes, skipped, _) = ImportService.approvedChanges(from: candidates)

    var edit = record
    edit.notes = "edited meanwhile"
    try await db.update(edit)  // bumps the revision after the preview was taken

    do {
      _ = try await db.commitImport(changes, skipped: skipped, token: "t")
      XCTFail("Expected staleEdit")
    } catch let error as DatabaseError {
      XCTAssertEqual(error, .staleEdit)
    }
    let all = try await db.list()
    XCTAssertEqual(all.map(\.company), ["Acme"], "the new row must not survive the rollback")
    XCTAssertEqual(all.first?.notes, "edited meanwhile")
  }
}

/// Canonical applied dates and the `inactive_at` column on new rows.
final class ImportDateAndInactivityTests: XCTestCase {
  func testOnlyCanonicalRealDaysAreAccepted() {
    for good in ["2026-01-05", "2024-02-29"] { XCTAssertTrue(isCanonicalDay(good), good) }
    for bad in ["2026-1-5", "2026-02-30", "26-01-05", "2026-01-05 ", "02026-01-05", "2025-02-29"] {
      XCTAssertFalse(isCanonicalDay(bad), bad)
    }
  }

  func testANonCanonicalDateIsRejectedOnCreateAndOnChange() async throws {
    let db = try makeDatabase()
    do {
      _ = try await db.create(Application(company: "A", roleTitle: "R", appliedDate: "2026-1-5"))
      XCTFail("expected invalidDate")
    } catch ValidationError.invalidDate {}
    var saved = try await db.create(
      Application(company: "A", roleTitle: "R", appliedDate: "2026-01-05"))
    saved.appliedDate = "2026-02-30"
    do {
      try await db.update(saved)
      XCTFail("expected invalidDate")
    } catch ValidationError.invalidDate {}
  }

  func testAnUnusualStoredDateDoesNotBlockEditingOtherFields() async throws {
    let url = try makeTempDirectory().appendingPathComponent("odd.sqlite")
    let db = try AppDatabase(path: url)
    try SQLiteDatabase(path: url).exec(
      "INSERT INTO applications(id,company,role_title,applied_date,created_at,updated_at) "
        + "VALUES(3,'Old','R','2026-8-1','t','t')")
    let fetched = try await db.application(id: 3)
    var row = try XCTUnwrap(fetched)
    row.notes = "still editable"
    let saved = try await db.update(row)
    XCTAssertEqual(saved.appliedDate, "2026-8-1", "kept exactly as stored")
  }

  func testImportBlocksANonCanonicalDate() throws {
    let records = try ApplicationCSV.parse(Data("company,role_title,applied_date\nA,R,2026-1-5\n".utf8))
    XCTAssertEqual(ImportService.preview(records, existing: []).first?.kind, .blocked)
  }

  func testInactiveAtMustBeATimestamp() throws {
    let records = try ApplicationCSV.parse(Data("company,role_title,inactive_at\nA,R,yes\n".utf8))
    XCTAssertEqual(ImportService.preview(records, existing: []).first?.kind, .blocked)
  }

  func testAnExportedInactiveRowImportsAsInactiveWithItsHistory() async throws {
    let source = try makeDatabase()
    let created = try await source.create(Application(company: "Gone", roleTitle: "R"))
    try await source.setInactive(id: created.id!, inactive: true)
    let exported = ApplicationCSV.export(try await source.list(ApplicationFilter(visibility: .all)))

    let target = try makeDatabase()
    var records = try ApplicationCSV.parse(exported)
    records = records.map { var r = $0; r.explicitID = nil; r.application.id = nil; return r }
    let (changes, skipped, errors) = ImportService.approvedChanges(
      from: ImportService.preview(records, existing: []))
    _ = try await target.commitImport(changes, skipped: skipped, errors: errors, token: "t")
    let rows = try await target.list(ApplicationFilter(visibility: .all))
    let row = try XCTUnwrap(rows.first)
    XCTAssertNotNil(row.inactiveAt)
    let history = try await target.events(for: row.id!).map(\.eventType)
    XCTAssertEqual(Set(history), ["created", "deactivated"])
  }
}

/// Parity case P1 (decision 4): an import that moves a status past Saved shows the applied date it
/// fills, tied to the status change.
final class ImportFillsAppliedDateTests: XCTestCase {
  private func records(_ csv: String) throws -> [ImportRecord] {
    try ApplicationCSV.parse(Data(csv.utf8))
  }

  func testTheReviewShowsTodayTiedToTheStatusChange() throws {
    let existing = [Application(id: 1, company: "Acme", roleTitle: "Engineer")]
    var candidate = try XCTUnwrap(
      ImportService.preview(
        try records("company,role_title,status\nAcme,Engineer,applied\n"), existing: existing,
        today: "2026-09-01"
      ).first)
    let date = try XCTUnwrap(candidate.changes.first { $0.field == .appliedDate })
    XCTAssertNil(date.old)
    XCTAssertEqual(date.new, "2026-09-01")
    XCTAssertEqual(date.dependsOn, .status)
    XCTAssertFalse(date.needsApproval)
    XCTAssertNotNil(date.note)

    // Declining the status change declines the date.
    XCTAssertEqual(candidate.result.status, .saved)
    XCTAssertNil(candidate.result.appliedDate)
    XCTAssertTrue(ImportService.approvedChanges(from: [candidate]).changes.isEmpty)
    candidate.replaceFields.insert(.status)
    XCTAssertEqual(candidate.result.status, .applied)
    XCTAssertEqual(candidate.result.appliedDate, "2026-09-01")
  }

  func testOnlyABlankDateOnAnExistingApplicationIsFilled() throws {
    let existing = [
      Application(id: 1, company: "Dated", roleTitle: "R", appliedDate: "2026-01-05"),
      Application(id: 2, company: "Given", roleTitle: "R"),
      Application(id: 3, company: "Stays", roleTitle: "R", status: .applied),
    ]
    let candidates = ImportService.preview(
      try records(
        "company,role_title,status,applied_date\nDated,R,applied,\nGiven,R,applied,2026-02-02\n"
          + "Stays,R,saved,\nNew,R,applied,\n"),
      existing: existing, today: "2026-09-01")
    // A stored date is never replaced by today.
    XCTAssertNil(candidates[0].changes.first { $0.field == .appliedDate })
    // A date the file gives is the file's own change, not one derived from the status.
    let given = try XCTUnwrap(candidates[1].changes.first { $0.field == .appliedDate })
    XCTAssertEqual(given.new, "2026-02-02")
    XCTAssertNil(given.dependsOn)
    // Moving back to Saved fills nothing; a row the import creates is left as the file has it.
    XCTAssertNil(candidates[2].changes.first { $0.field == .appliedDate })
    XCTAssertEqual(candidates[3].kind, .create)
    XCTAssertNil(candidates[3].result.appliedDate)
  }

  func testTheCommitStoresWhatTheReviewShowed() async throws {
    let db = try makeDatabase()
    let accepted = try await db.create(Application(company: "Yes", roleTitle: "R"))
    let declined = try await db.create(Application(company: "No", roleTitle: "R"))
    let list = try await db.list()
    var candidates = ImportService.preview(
      try records("company,role_title,status\nYes,R,applied\nNo,R,applied\n"), existing: list)
    let shown = candidates[0].changes.first { $0.field == .appliedDate }?.new
    XCTAssertEqual(shown, IndiaTime.today())
    candidates[0].replaceFields.insert(.status)
    let (changes, skipped, _) = ImportService.approvedChanges(from: candidates)
    _ = try await db.commitImport(changes, skipped: skipped, token: "p1")

    let yes = try await db.application(id: accepted.id!)
    XCTAssertEqual(yes?.status, .applied)
    XCTAssertEqual(yes?.appliedDate, shown)
    let no = try await db.application(id: declined.id!)
    XCTAssertEqual(no?.status, .saved)
    XCTAssertNil(no?.appliedDate)
  }
}
