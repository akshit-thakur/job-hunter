import XCTest

@testable import JobHunter

/// Unrecognised legacy values, the unsaved-edits guard, the data-folder choice and browser statistics.
final class UnrecognizedValueTests: XCTestCase {
  private func storeWithOddRow() throws -> (AppDatabase, URL) {
    let url = try makeTempDirectory().appendingPathComponent("odd.sqlite")
    let db = try AppDatabase(path: url)
    let raw = try SQLiteDatabase(path: url)
    try raw.exec(
      """
      INSERT INTO applications(id,company,role_title,status,source,work_mode,created_at,updated_at)
      VALUES(5,'Acme','Dev','mystery','carrier_pigeon',NULL,'t','t');
      """)
    return (db, url)
  }

  private func column(_ url: URL, _ name: String) throws -> Any? {
    try SQLiteDatabase(path: url).rows("SELECT \(name) FROM applications WHERE id=5").first?.values[
      0]
  }

  func testUnrecognisedValuesAreReportedOnTheModel() async throws {
    let (db, _) = try storeWithOddRow()
    let row = try await db.application(id: 5)
    XCTAssertEqual(row?.status, .saved)
    XCTAssertEqual(row?.unrecognized["status"], "mystery")
    XCTAssertEqual(row?.unrecognized["source"], "carrier_pigeon")
    XCTAssertEqual(row?.unrecognized["work_mode"], "(empty)")
  }

  func testEditingOtherFieldsKeepsTheStoredTextExactly() async throws {
    let (db, url) = try storeWithOddRow()
    var row = try await db.application(id: 5)!
    row.notes = "edited"
    try await db.update(row)
    XCTAssertEqual(try column(url, "status") as? String, "mystery")
    XCTAssertEqual(try column(url, "source") as? String, "carrier_pigeon")
    XCTAssertTrue(try column(url, "work_mode") is NSNull, "NULL stays NULL")
    XCTAssertEqual(try column(url, "notes") as? String, "edited")
    let history = try await db.events(for: 5)
    XCTAssertEqual(history.map(\.eventType), ["note_added"], "no status change is logged")
  }

  func testChoosingADifferentValueReplacesIt() async throws {
    let (db, url) = try storeWithOddRow()
    var row = try await db.application(id: 5)!
    row.status = .applied
    row.workMode = .remote
    try await db.update(row)
    XCTAssertEqual(try column(url, "status") as? String, "applied")
    XCTAssertEqual(try column(url, "work_mode") as? String, "remote")
    XCTAssertEqual(try column(url, "source") as? String, "carrier_pigeon", "untouched field kept")
    let saved = try await db.application(id: 5)
    XCTAssertNil(saved?.unrecognized["status"])
  }

  func testAnImportMergeDoesNotRewriteUnrecognisedText() async throws {
    let (db, url) = try storeWithOddRow()
    let existing = try await db.list(ApplicationFilter(visibility: .all, sort: .recentlyUpdated))
    let records = try ApplicationCSV.parse(
      Data("company,role_title,location\nAcme,Dev,Pune\n".utf8))
    let (changes, skipped, _) = ImportService.approvedChanges(
      from: ImportService.preview(records, existing: existing))
    _ = try await db.commitImport(changes, skipped: skipped, token: "t")
    XCTAssertEqual(try column(url, "status") as? String, "mystery")
    XCTAssertEqual(try column(url, "location") as? String, "Pune")
  }

  func testRecognisedRowsHaveNoNotes() async throws {
    let db = try makeDatabase()
    let created = try await db.create(Application(company: "A", roleTitle: "R"))
    XCTAssertTrue(created.unrecognized.isEmpty)
  }
}

@MainActor
final class AppStateGuardTests: XCTestCase {
  private func makeState() throws -> AppState {
    makeAppState(paths: AppPaths(root: try makeTempDirectory().appendingPathComponent("JobHunter")))
  }

  func testActionsRunImmediatelyWhenNothingIsUnsaved() throws {
    let state = try makeState()
    var ran = false
    state.proceedDiscardingEdits { ran = true }
    XCTAssertTrue(ran)
    XCTAssertNil(state.discardPrompt)
  }

  func testUnsavedEditsHoldTheActionUntilTheUserAgrees() throws {
    let state = try makeState()
    state.hasUnsavedEdits = true
    var ran = false
    state.proceedDiscardingEdits { ran = true }
    XCTAssertFalse(ran)
    let prompt = try XCTUnwrap(state.discardPrompt)
    state.confirmDiscard(prompt)
    XCTAssertTrue(ran)
    XCTAssertFalse(state.hasUnsavedEdits)
    XCTAssertNil(state.discardPrompt)
  }

  func testDecliningLeavesEverythingAsItWas() throws {
    let state = try makeState()
    state.hasUnsavedEdits = true
    var ran = false
    state.proceedDiscardingEdits { ran = true }
    state.discardPrompt = nil  // "Keep Editing"
    XCTAssertFalse(ran)
    XCTAssertTrue(state.hasUnsavedEdits)
  }

  func testSwitchingStoresOpensTheOtherFolderAndLeavesTheFirstIntact() async throws {
    let first = AppPaths(root: try makeTempDirectory().appendingPathComponent("One"))
    let second = AppPaths(root: try makeTempDirectory().appendingPathComponent("Two"))
    let state = makeAppState(paths: first)
    _ = try await XCTUnwrap(state.database).create(Application(company: "InFirst", roleTitle: "R"))
    state.switchStore(to: second)
    XCTAssertEqual(state.paths.root, second.root)
    let inSecond = try await XCTUnwrap(state.database).list().count
    XCTAssertEqual(inSecond, 0)
    state.switchStore(to: first)
    let back = try await XCTUnwrap(state.database).list().map(\.company)
    XCTAssertEqual(back, ["InFirst"])
  }

  func testReloadWritesBrowserStatistics() async throws {
    let paths = AppPaths(root: try makeTempDirectory().appendingPathComponent("JobHunter"))
    let state = makeAppState(paths: paths)
    _ = try await XCTUnwrap(state.database).create(
      Application(company: "A", roleTitle: "R", status: .hrScreen))
    await state.reload()
    let data = try Data(contentsOf: paths.root.appendingPathComponent(BrowserStats.fileName))
    let stats = try JSONDecoder().decode(BrowserStats.self, from: data)
    XCTAssertEqual(stats.active, 1)
    XCTAssertEqual(stats.interviewing, 1)
    XCTAssertEqual(stats.weeklyTarget, 25)
  }
}

final class DataFolderResolutionTests: XCTestCase {
  private func defaults() -> UserDefaults {
    let name = "jh-test-\(UUID().uuidString)"
    let suite = UserDefaults(suiteName: name)!
    addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
    return suite
  }

  func testEnvironmentBeatsChosenFolderBeatsDefault() {
    let suite = defaults()
    XCTAssertEqual(AppPaths.resolve(environment: [:], defaults: suite).root, AppPaths.defaultRoot)
    suite.set("/tmp/chosen", forKey: AppPaths.dataFolderKey)
    XCTAssertEqual(AppPaths.resolve(environment: [:], defaults: suite).root.path, "/tmp/chosen")
    XCTAssertEqual(
      AppPaths.resolve(environment: ["JOBHUNTER_HOME": "/tmp/env"], defaults: suite).root.path,
      "/tmp/env")
  }

  func testCustomAndStoreDetection() throws {
    XCTAssertFalse(AppPaths(root: AppPaths.defaultRoot).isCustom)
    let paths = AppPaths(root: try makeTempDirectory())
    XCTAssertTrue(paths.isCustom)
    XCTAssertFalse(paths.hasStore)
    _ = try AppDatabase(path: paths.database)
    XCTAssertTrue(paths.hasStore)
  }
}
