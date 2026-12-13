import AppKit
import XCTest

@testable import JobHunter

@MainActor
final class AppStateTests: XCTestCase {
  private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0])

  private func makeState() throws -> (AppState, AppPaths) {
    let paths = AppPaths(root: try makeTempDirectory().appendingPathComponent("JobHunter"))
    return (makeAppState(paths: paths), paths)
  }

  func testFreshInstallOpensAnEmptyStore() throws {
    let (state, paths) = try makeState()
    XCTAssertNil(state.startupError)
    XCTAssertNotNil(state.database)
    XCTAssertTrue(FileManager.default.fileExists(atPath: paths.database.path))
  }

  func testMissingDatabaseBesideOrphanedAttachmentsStopsInsteadOfCreatingAnEmptyStore() throws {
    let root = try makeTempDirectory().appendingPathComponent("JobHunter")
    let paths = AppPaths(root: root)
    try FileManager.default.createDirectory(
      at: paths.attachments.appendingPathComponent("7"), withIntermediateDirectories: true)
    try png.write(to: paths.attachments.appendingPathComponent("7/shot.png"))

    let state = makeAppState(paths: paths)
    XCTAssertNil(state.database)
    XCTAssertNotNil(state.startupError)
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: paths.database.path),
      "no replacement database may be created")
  }

  func testSaveCaptureStoresApplicationAndScreenshotAndRemovesTheTempFile() async throws {
    let (state, paths) = try makeState()
    let temp = try CaptureService.temporaryFile(named: "Screenshot 2026-10-27 at 09.15.00.png")
    try png.write(to: temp)
    let outcome = await state.add(
      Application(
        company: "Acme", roleTitle: "Dev", source: .linkedin, status: .applied,
        appliedDate: "2026-10-27"), screenshots: [temp])
    XCTAssertNotNil(outcome.saved)
    XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path), "temp capture is cleaned up")
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: temp.deletingLastPathComponent().path),
      "and so is its private folder")

    let saved = try await XCTUnwrap(state.database).list().first
    XCTAssertEqual(saved?.source, .linkedin)
    XCTAssertEqual(saved?.status, .applied)
    let images = try await XCTUnwrap(state.database).images(for: saved!.id!)
    XCTAssertEqual(images.count, 1)
    XCTAssertEqual(images[0].originalFilename, "Screenshot 2026-10-27 at 09.15.00.png")
    XCTAssertTrue(images[0].storedPath.hasPrefix("captures/"))
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: paths.attachments.appendingPathComponent(images[0].storedPath).path))
  }

  func testInvalidScreenshotSavesNothing() async throws {
    let (state, paths) = try makeState()
    let bad = try makeTempDirectory().appendingPathComponent("fake.png")
    try Data("not an image".utf8).write(to: bad)
    let outcome = await state.add(Application(company: "Acme", roleTitle: "Dev"), screenshots: [bad])
    XCTAssertNotNil(outcome.failure)
    let count = try await XCTUnwrap(state.database).list(ApplicationFilter(visibility: .all, sort: .recentlyUpdated))
      .count
    XCTAssertEqual(
      count, 0, "no application may be saved with an attachment that failed validation")
    let stored =
      (try? FileManager.default.contentsOfDirectory(atPath: paths.attachments.path)) ?? []
    XCTAssertTrue(stored.isEmpty)
  }

  func testCaptureWithoutScreenshotWorksAndInvalidApplicationReturnsAMessage() async throws {
    let (state, _) = try makeState()
    let ok = await state.add(Application(company: "A", roleTitle: "R"))
    XCTAssertNotNil(ok.saved)
    let blank = await state.add(Application(company: "", roleTitle: "R"))
    XCTAssertEqual(blank.failure, ValidationError.missingCompanyOrRole.errorDescription)
  }

  // MARK: Duplicate warning

  func testAddStopsAtALikelyDuplicateUntilConfirmed() async throws {
    let (state, _) = try makeState()
    let database = try XCTUnwrap(state.database)
    let first = try await database.create(
      Application(company: "Acme", roleTitle: "Engineer", status: .applied))
    let outcome = await state.add(Application(company: " ACME ", roleTitle: "engineer"))
    XCTAssertEqual(outcome, .duplicate(of: first))
    var count = try await database.list(ApplicationFilter(visibility: .all)).count
    XCTAssertEqual(count, 1, "nothing is written until the user confirms")

    let confirmed = await state.add(
      Application(company: " ACME ", roleTitle: "engineer"), confirmDuplicate: true)
    XCTAssertNotNil(confirmed.saved)
    count = try await database.list(ApplicationFilter(visibility: .all)).count
    XCTAssertEqual(count, 2)
  }

  func testBlankFormFailsBeforeTheDuplicateCheck() async throws {
    let (state, _) = try makeState()
    _ = try await XCTUnwrap(state.database).create(Application(company: "Acme", roleTitle: "Dev"))
    let outcome = await state.add(Application(company: "Acme", roleTitle: " "))
    XCTAssertEqual(outcome.failure, ValidationError.missingCompanyOrRole.errorDescription)
  }

  func testDuplicateCheckRunsBeforeAnyScreenshotIsStaged() async throws {
    let (state, paths) = try makeState()
    _ = try await XCTUnwrap(state.database).create(Application(company: "Acme", roleTitle: "Dev"))
    let temp = try CaptureService.temporaryFile(named: "shot.png")
    try png.write(to: temp)
    let outcome = await state.add(
      Application(company: "Acme", roleTitle: "Dev"), screenshots: [temp])
    guard case .duplicate = outcome else { return XCTFail("expected a duplicate, got \(outcome)") }
    XCTAssertTrue(FileManager.default.fileExists(atPath: temp.path), "the form still owns it")
    let stored =
      (try? FileManager.default.subpathsOfDirectory(atPath: paths.attachments.path)) ?? []
    XCTAssertFalse(stored.contains { $0.hasSuffix(".png") })
    AppState.removeTemporary(temp)
  }

  // MARK: Several screenshots

  func testAddWithSeveralScreenshotsSavesThemAllTogether() async throws {
    let (state, _) = try makeState()
    let one = try CaptureService.temporaryFile(named: "one.png")
    let two = try CaptureService.temporaryFile(named: "two.png")
    try png.write(to: one)
    try png.write(to: two)
    let outcome = await state.add(
      Application(company: "Acme", roleTitle: "Dev"), screenshots: [one, two])
    let saved = try XCTUnwrap(outcome.saved)
    let database = try XCTUnwrap(state.database)
    let images = try await database.images(for: saved.id!)
    XCTAssertEqual(images.map(\.originalFilename), ["one.png", "two.png"])
    let events = try await database.events(for: saved.id!).map(\.eventType)
    XCTAssertEqual(events.filter { $0 == "image_added" }.count, 2)
    XCTAssertFalse(FileManager.default.fileExists(atPath: one.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: two.path))
  }

  func testAddWithSeveralScreenshotsIsAllOrNothing() async throws {
    let (state, paths) = try makeState()
    let good = try CaptureService.temporaryFile(named: "good.png")
    try png.write(to: good)
    let bad = try CaptureService.temporaryFile(named: "bad.png")
    try Data("not an image".utf8).write(to: bad)
    let outcome = await state.add(
      Application(company: "Acme", roleTitle: "Dev"), screenshots: [good, bad])
    XCTAssertNotNil(outcome.failure)
    let count = try await XCTUnwrap(state.database).list(ApplicationFilter(visibility: .all)).count
    XCTAssertEqual(count, 0)
    let stored =
      (try? FileManager.default.subpathsOfDirectory(atPath: paths.attachments.path)) ?? []
    XCTAssertFalse(stored.contains { $0.hasSuffix(".png") }, "the first file is unstaged again")
    XCTAssertTrue(FileManager.default.fileExists(atPath: good.path), "the form keeps its files")
    AppState.removeTemporary(good)
    AppState.removeTemporary(bad)
  }

  // MARK: Saved filter

  func testFilterSurvivesARelaunch() throws {
    let paths = AppPaths(root: try makeTempDirectory().appendingPathComponent("JobHunter"))
    let defaults = makeDefaults()
    let first = AppState(paths: paths, defaults: defaults)
    let chosen = ApplicationFilter(
      search: "acme", status: .applied, source: .linkedin, workMode: .remote,
      visibility: .inactive, sort: .location)
    first.filter = chosen
    let relaunched = AppState(paths: paths, defaults: defaults)
    XCTAssertEqual(relaunched.filter, chosen)
  }

  func testDefaultFilterIsStoredAsNothing() throws {
    let paths = AppPaths(root: try makeTempDirectory().appendingPathComponent("JobHunter"))
    let defaults = makeDefaults()
    let state = AppState(paths: paths, defaults: defaults)
    state.filter.search = "x"
    XCTAssertNotNil(defaults.data(forKey: AppState.filterKey))
    state.filter = ApplicationFilter()
    XCTAssertNil(defaults.data(forKey: AppState.filterKey))
  }

  func testUnknownStoredValuesFallBackToDefaults() throws {
    let defaults = makeDefaults()
    let json = #"{"search":"acme","status":"ghosted","sort":"bogus","visibility":"applied"}"#
    defaults.set(Data(json.utf8), forKey: AppState.filterKey)
    let filter = AppState.loadFilter(from: defaults)
    XCTAssertEqual(filter, ApplicationFilter(search: "acme"))
    defaults.set(Data("not json".utf8), forKey: AppState.filterKey)
    XCTAssertEqual(AppState.loadFilter(from: defaults), ApplicationFilter())
  }

  // MARK: Saving from the browser

  private func link(_ query: String) -> URL {
    URL(string: "jobhunter://quick-add?\(query)")!
  }

  func testAutosaveLinkSavesWithoutAFormAndNotifies() async throws {
    let (state, _) = try makeState()
    var notified = [Application]()
    state.notifySaved = { notified.append($0) }
    let draft = try XCTUnwrap(
      CaptureDraft(
        url: link("company=Acme&role=Dev&url=https%3A%2F%2Fwww.linkedin.com%2Fjobs%2F1&autosave=1")))
    await state.autosave(draft)
    XCTAssertNil(state.quickAddDraft, "no form is shown")
    XCTAssertNil(state.revealedApplicationID, "the window is left alone")
    XCTAssertEqual(notified.map(\.company), ["Acme"])
    let saved = try await XCTUnwrap(state.database).list().first
    XCTAssertEqual(saved?.status, .applied)
    XCTAssertEqual(saved?.appliedDate, DisplayDate.today())
    XCTAssertEqual(saved?.source, .linkedin)
  }

  func testAutosaveOpensQuickAddForADuplicateOrABlankRole() async throws {
    let (state, _) = try makeState()
    var notified = [Application]()
    state.notifySaved = { notified.append($0) }
    let existing = try await XCTUnwrap(state.database).create(
      Application(company: "Acme", roleTitle: "Dev"))

    await state.autosave(try XCTUnwrap(CaptureDraft(url: link("company=acme&role=dev&autosave=1"))))
    XCTAssertEqual(state.quickAddDraft?.duplicateOf, existing)
    XCTAssertTrue(state.quickAddDraft?.notice?.contains("duplicate") == true)
    XCTAssertEqual(state.quickAddDraft?.company, "acme", "what the browser sent is kept")

    state.quickAddDraft = nil
    await state.autosave(try XCTUnwrap(CaptureDraft(url: link("company=Globex&autosave=1"))))
    XCTAssertNotNil(state.quickAddDraft?.notice)
    XCTAssertEqual(state.quickAddDraft?.company, "Globex")

    XCTAssertTrue(notified.isEmpty)
    let count = try await XCTUnwrap(state.database).list(ApplicationFilter(visibility: .all)).count
    XCTAssertEqual(count, 1)
  }

  func testAttachFailureDoesNotLeaveAnOrphanFileOrEvent() async throws {
    let (state, paths) = try makeState()
    let database = try XCTUnwrap(state.database)
    let app = try await database.create(Application(company: "A", roleTitle: "R"))
    let bad = try makeTempDirectory().appendingPathComponent("x.png")
    try Data("nope".utf8).write(to: bad)
    let attached = await state.attach(bad, to: app)
    XCTAssertFalse(attached)
    XCTAssertNotNil(state.alert, "the failure must be shown to the user")
    let history = try await database.events(for: app.id!).map(\.eventType)
    XCTAssertEqual(history, ["created"])
    let folder = paths.attachments.appendingPathComponent(String(app.id!))
    XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
  }

  func testAttachStoresFileRowAndEvent() async throws {
    let (state, paths) = try makeState()
    let database = try XCTUnwrap(state.database)
    let app = try await database.create(Application(company: "A", roleTitle: "R"))
    let good = try makeTempDirectory().appendingPathComponent("shot.png")
    try png.write(to: good)
    let attached = await state.attach(good, to: app)
    XCTAssertTrue(attached)
    let image = try await database.images(for: app.id!).first
    XCTAssertEqual(image?.originalFilename, "shot.png")
    let url = try XCTUnwrap(state.attachmentURL(for: image!))
    XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    XCTAssertTrue(url.path.hasPrefix(paths.attachments.path))
  }

  func testReloadAppliesTheFilter() async throws {
    let (state, _) = try makeState()
    let database = try XCTUnwrap(state.database)
    _ = try await database.create(Application(company: "Acme", roleTitle: "Dev"))
    _ = try await database.create(Application(company: "Globex", roleTitle: "Dev"))
    state.filter.search = "acme"
    await state.reload()
    XCTAssertEqual(state.applications.map(\.company), ["Acme"])
    XCTAssertEqual(state.metrics.total, 2, "metrics ignore list filters")
  }

  func testBulkUpdateFailureIsReportedAndChangesNothing() async throws {
    let (state, _) = try makeState()
    let database = try XCTUnwrap(state.database)
    let a = try await database.create(Application(company: "A", roleTitle: "R"))
    let done = await state.bulkUpdate(
      ids: [a.id!, 4040], status: .applied, source: nil, workMode: nil)
    XCTAssertFalse(done)
    XCTAssertNotNil(state.alert)
    let stored = try await database.application(id: a.id!)
    XCTAssertEqual(stored?.status, .saved)
  }

  func testWeeklyTargetRoundTripsThroughState() async throws {
    let (state, _) = try makeState()
    await state.setWeeklyTarget(12)
    XCTAssertEqual(state.metrics.weeklyTarget, 12)
  }

  // MARK: Restore

  private func makeBackup(of company: String) async throws -> URL {
    let other = AppPaths(root: try makeTempDirectory().appendingPathComponent("JobHunter"))
    let source = try AppDatabase(path: other.database)
    _ = try await source.create(Application(company: company, roleTitle: "R"))
    await source.close()
    try FileManager.default.createDirectory(at: other.attachments, withIntermediateDirectories: true)
    return try BackupService(databaseURL: other.database, attachmentsURL: other.attachments)
      .createBackup(destination: other.backups)
  }

  private func companies(at url: URL) throws -> [String] {
    try SQLiteDatabase(path: url).rows("SELECT company FROM applications ORDER BY id")
      .compactMap { $0.string(0) }
  }

  func testReplacingTheStoreReopensItEvenWhenTheOldOneCannotBeCheckpointed() async throws {
    let (state, _) = try makeState()
    let old = try XCTUnwrap(state.database)
    await old.close()  // a closed store cannot checkpoint, so a throwing close() would stop here
    _ = try await state.replaceStore {}
    XCTAssertNotNil(state.database)
    XCTAssertFalse(try XCTUnwrap(state.database) === old)
  }

  func testAClosedStoreSaysSoInsteadOfSQLitesMisuseText() async throws {
    let db = try makeDatabase()
    await db.close()
    await db.close()  // twice is harmless
    do {
      _ = try await db.list()
      XCTFail("a closed store must refuse")
    } catch { XCTAssertEqual(error as? DatabaseError, .closed) }
  }

  func testLegacyImportClosesTheOldStoreAndLaterWritesSurviveARelaunch() async throws {
    let legacy = try makeTempDirectory().appendingPathComponent("job_tracker.db")
    var sql = "PRAGMA journal_mode=WAL;\n" + Schema.baselineDDL + "\n"
    for number in 1...21 {
      sql += "INSERT INTO migrations VALUES('\(String(format: "%03d", number))_step','x');\n"
    }
    sql += "INSERT INTO migrations VALUES('\(Schema.legacyFinalMigration)','2026-08-16T04:43:48+05:30');\n"
    sql += "INSERT INTO app_metadata VALUES('schema_version','1','2026-08-16T04:43:48+05:30');\n"
    sql += """
      INSERT INTO applications(id,company,role_title,status,created_at,updated_at)
      VALUES(7,'Legacy Co','Engineer','applied','2026-08-16T04:43:48+05:30','2026-08-16T04:43:48+05:30');
      """
    try makeRawDatabase(at: legacy, sql)

    // An empty store: with applications in it the import asks first, in a modal alert.
    let (state, paths) = try makeState()
    let old = try XCTUnwrap(state.database)
    await state.importLegacy(databaseURL: legacy, uploadsURL: nil)
    XCTAssertEqual(state.alert?.title, "Import complete", state.alert?.message ?? "")
    do {
      _ = try await old.create(Application(company: "Stale", roleTitle: "R"))
      XCTFail("the old handle must be closed")
    } catch { XCTAssertEqual(error as? DatabaseError, .closed) }

    _ = await state.add(Application(company: "After", roleTitle: "R"))
    let relaunched = makeAppState(paths: paths)
    let stored = try await XCTUnwrap(relaunched.database).list(.init(visibility: .all))
    XCTAssertEqual(Set(stored.map(\.company)), ["Legacy Co", "After"])
  }

  func testRestoreClosesTheOldStoreAndWritesAfterwardsReachTheRestoredOne() async throws {
    let (state, paths) = try makeState()
    _ = await state.add(Application(company: "Live", roleTitle: "R"))
    let old = try XCTUnwrap(state.database)
    let backup = try await makeBackup(of: "FromBackup")

    let result = try await state.restore(from: backup)
    XCTAssertEqual(result.applications, 1)
    XCTAssertFalse(try XCTUnwrap(state.database) === old)
    XCTAssertEqual(state.applications.map(\.company), ["FromBackup"])
    // The old connection was closed before its files were moved: it can no longer write anywhere.
    let stale = await Result { try await old.create(Application(company: "Stale", roleTitle: "R")) }
    XCTAssertThrowsError(try stale.get())

    _ = await state.add(Application(company: "After", roleTitle: "R"))
    XCTAssertEqual(try companies(at: paths.database), ["FromBackup", "After"])
    let previous = try XCTUnwrap(result.previousStore)
    XCTAssertEqual(try companies(at: previous.appendingPathComponent("job-hunter.sqlite")), ["Live"])
  }

  func testRestoreWorksFromTheStartupErrorScreenButNotOverAPendingJournal() async throws {
    let root = try makeTempDirectory().appendingPathComponent("JobHunter")
    let paths = AppPaths(root: root)
    // Screenshots without a database: the app stops with a startup error instead of an empty store.
    try FileManager.default.createDirectory(
      at: paths.attachments.appendingPathComponent("7"), withIntermediateDirectories: true)
    try png.write(to: paths.attachments.appendingPathComponent("7/shot.png"))
    let state = makeAppState(paths: paths)
    XCTAssertNil(state.database)
    let backup = try await makeBackup(of: "FromBackup")

    let journal = paths.staging.appendingPathComponent(StoreSwap.journalName)
    try FileManager.default.createDirectory(at: paths.staging, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: journal)
    do {
      try await state.restore(from: backup)
      XCTFail("a pending journal must not be overwritten")
    } catch {}
    XCTAssertEqual(try Data(contentsOf: journal), Data("{}".utf8))

    try FileManager.default.removeItem(at: journal)
    try await state.restore(from: backup)
    XCTAssertNil(state.startupError)
    XCTAssertEqual(state.applications.map(\.company), ["FromBackup"])
  }

  func testAFailedRestoreReopensTheOriginalStore() async throws {
    let (state, paths) = try makeState()
    _ = await state.add(Application(company: "Live", roleTitle: "R"))
    let notABackup = try makeTempDirectory()

    do {
      try await state.restore(from: notABackup)
      XCTFail("Restoring a folder without a manifest must fail")
    } catch {}
    XCTAssertNotNil(state.database)
    XCTAssertEqual(state.applications.map(\.company), ["Live"])
    _ = await state.add(Application(company: "StillWorks", roleTitle: "R"))
    XCTAssertEqual(try companies(at: paths.database), ["Live", "StillWorks"])
  }

  // MARK: Quick Add arriving while one is open

  func testADraftArrivingWhileQuickAddIsOpenWaitsInsteadOfReplacingIt() throws {
    let (state, _) = try makeState()
    var first = CaptureDraft()
    first.company = "Typing"
    state.presentQuickAdd(first)
    let open = try XCTUnwrap(state.quickAddDraft)

    var second = CaptureDraft()
    second.company = "FromBrowser"
    state.presentQuickAdd(second)
    state.presentQuickAdd(CaptureDraft())  // the shortcut again: just brings the window forward
    XCTAssertEqual(state.quickAddDraft?.id, open.id, "the open form must not be replaced")
    XCTAssertEqual(state.queuedQuickAddDrafts.map(\.company), ["FromBrowser"])

    state.quickAddDraft = nil  // the sheet closes
    state.quickAddDismissed()
    XCTAssertEqual(state.quickAddDraft?.company, "FromBrowser")
    XCTAssertTrue(try XCTUnwrap(state.quickAddDraft?.notice).contains("after the previous Quick Add"))
    XCTAssertTrue(state.queuedQuickAddDrafts.isEmpty)
  }

  func testTwoAutosavesOfTheSameJobAtOnceSaveItOnce() async throws {
    let (state, paths) = try makeState()
    var notified: [String] = []
    state.notifySaved = { notified.append($0.company) }
    let link = URL(string: "jobhunter://quick-add?company=Acme&role=Dev&autosave=1")!
    let draft = try XCTUnwrap(CaptureDraft(url: link))
    async let first: Void = state.autosave(draft)
    async let second: Void = state.autosave(draft)
    _ = await (first, second)

    XCTAssertEqual(notified, ["Acme"])
    XCTAssertNotNil(state.quickAddDraft?.duplicateOf, "the second one opens for review")
    let rows = try SQLiteDatabase(path: paths.database).rows("SELECT COUNT(*) FROM applications")
    XCTAssertEqual(rows.first?.int64(0), 1)
  }

  // MARK: Import review

  func testAnImportReviewedAgainstOneStoreIsNotCommittedToAnother() async throws {
    let (state, _) = try makeState()
    let file = try makeTempDirectory().appendingPathComponent("in.csv")
    try Data("company,role_title\nAcme,Engineer\n".utf8).write(to: file)
    let coordinator = ImportCoordinator(state: state)
    await coordinator.load(file)
    XCTAssertEqual(coordinator.committableCount, 1)

    let other = try AppDatabase(path: try makeTempDirectory().appendingPathComponent("o.sqlite"))
    state.database = other  // a data-folder switch while the review was open
    coordinator.commit()
    XCTAssertTrue(try XCTUnwrap(coordinator.error).contains("another store"))
    XCTAssertFalse(coordinator.isWorking)
    let rows = try await other.list(ApplicationFilter(visibility: .all))
    XCTAssertTrue(rows.isEmpty)
  }

  // MARK: Autosave token

  func testAnAutosaveLinkSavesOnlyWithTheHelpersToken() async throws {
    let (state, paths) = try makeState()
    var notified: [String] = []
    state.notifySaved = { notified.append($0.company) }
    let token = try XCTUnwrap(AutosaveToken.current(in: paths.root))

    XCTAssertNil(state.handle(url: link("company=Forged&role=Dev&autosave=1")))
    XCTAssertEqual(state.quickAddDraft?.company, "Forged", "without a token it opens for review")
    XCTAssertTrue(state.quickAddDraft?.notice?.contains("did not come from") == true)
    state.quickAddDraft = nil
    XCTAssertNil(state.handle(url: link("company=Guess&role=Dev&autosave=1&token=\(String(repeating: "0", count: 64))")))
    XCTAssertEqual(state.quickAddDraft?.company, "Guess")
    state.quickAddDraft = nil

    await state.handle(url: link("company=Real&role=Dev&autosave=1&token=\(token)"))?.value
    XCTAssertEqual(notified, ["Real"])
    XCTAssertNil(state.quickAddDraft)
  }

  func testTheTokenIsStableAndOwnerOnly() throws {
    let root = try makeTempDirectory()
    let token = try XCTUnwrap(AutosaveToken.current(in: root))
    XCTAssertEqual(token.count, 64)
    XCTAssertEqual(AutosaveToken.current(in: root), token)
    let file = root.appendingPathComponent(AutosaveToken.fileName)
    let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
    XCTAssertEqual(mode, 0o600)
    XCTAssertTrue(AutosaveToken.matches(token, in: root))
    XCTAssertFalse(AutosaveToken.matches(token.uppercased() + "x", in: root))
    XCTAssertFalse(AutosaveToken.matches(nil, in: root))
  }

  // MARK: Pending screenshots

  func testAddingScreenshotsCopiesImagesAndRefusesOthersUpFront() async throws {
    let folder = try makeTempDirectory()
    let image = folder.appendingPathComponent("shot.png")
    let pngBytes = try XCTUnwrap(
      NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
      )?.representation(using: .png, properties: [:]))
    try pngBytes.write(to: image)
    let text = folder.appendingPathComponent("notes.txt")
    try Data("hello".utf8).write(to: text)
    let huge = folder.appendingPathComponent("huge.png")
    FileManager.default.createFile(atPath: huge.path, contents: nil)
    let handle = try FileHandle(forWritingTo: huge)
    try handle.truncate(atOffset: UInt64(AttachmentService.maxBytes + 1))
    try handle.close()

    let pending = PendingScreenshots()
    await pending.add(files: [image, text, huge])
    XCTAssertEqual(pending.items.map(\.name), ["shot.png"])
    XCTAssertNotEqual(pending.items.first?.url, image, "a private copy, never the original")
    let error = try XCTUnwrap(pending.error)
    XCTAssertTrue(error.contains("notes.txt"))
    XCTAssertTrue(error.contains("Larger than 10 MiB: huge.png"))

    let copy = try XCTUnwrap(pending.items.first?.url)
    pending.discardAll()
    XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: image.path))
  }

  func testACaptureFinishingAfterTheFormClosedIsRemoved() throws {
    let pending = PendingScreenshots()
    pending.discardAll()  // the sheet closed
    let late = try CaptureService.temporaryFile(named: "late.png")
    try png.write(to: late)
    XCTAssertFalse(pending.append(late))
    XCTAssertFalse(FileManager.default.fileExists(atPath: late.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: late.deletingLastPathComponent().path))
  }
}

/// JA-02 and JA-12: what a quit would lose, and the limit on captures waiting for review.
@MainActor
final class QuitAndQueueTests: XCTestCase {
  private func makeState() throws -> AppState {
    makeAppState(paths: AppPaths(root: try makeTempDirectory().appendingPathComponent("JobHunter")))
  }

  private func draft(_ company: String) -> CaptureDraft {
    var draft = CaptureDraft()
    draft.company = company
    return draft
  }

  func testQuitAsksForEditsFormInputAndWaitingCaptures() throws {
    let state = try makeState()
    XCTAssertEqual(state.unsavedWorkOnQuit, [])

    state.presentQuickAdd()
    XCTAssertEqual(state.unsavedWorkOnQuit, [], "an empty Quick Add loses nothing")
    state.formHasInput = true
    XCTAssertEqual(state.unsavedWorkOnQuit, ["Quick Add has input that is not saved."])
    state.presentQuickAdd(draft("FromBrowser"))
    XCTAssertEqual(state.unsavedWorkOnQuit.count, 2)
    XCTAssertTrue(state.unsavedWorkOnQuit[1].hasPrefix("1 browser capture"))

    state.quickAddDraft = nil
    state.formHasInput = false
    state.quickAddDismissed()  // the waiting capture opens
    state.quickAddDraft = nil
    state.newApplicationDraft = ApplicationDraft(application: Application(company: "", roleTitle: ""))
    state.formHasInput = true
    XCTAssertEqual(state.unsavedWorkOnQuit, ["New Application has input that is not saved."])

    state.newApplicationDraft = nil
    state.hasUnsavedEdits = true
    XCTAssertEqual(
      state.unsavedWorkOnQuit, ["The application you are editing has changes that are not saved."])
  }

  func testOnlyTheNewestTwentyCapturesWait() throws {
    let state = try makeState()
    state.presentQuickAdd(draft("Open"))
    for n in 1...25 { state.presentQuickAdd(draft("C\(n)")) }
    XCTAssertEqual(state.queuedQuickAddDrafts.count, 20)
    XCTAssertEqual(state.queuedQuickAddDrafts.first?.company, "C6")
    XCTAssertEqual(state.queuedQuickAddDrafts.last?.company, "C25")
  }
}

/// JA-06: a save that meets a conflicting change offers Reload instead of only an alert.
@MainActor
final class EditConflictTests: XCTestCase {
  func testAConflictingSaveOffersTheStoredVersion() async throws {
    let state = makeAppState(
      paths: AppPaths(root: try makeTempDirectory().appendingPathComponent("JobHunter")))
    let db = try XCTUnwrap(state.database)
    let opened = try await db.create(Application(company: "A", roleTitle: "R"))
    var elsewhere = opened
    elsewhere.notes = "changed elsewhere"
    try await db.update(elsewhere)

    var mine = opened
    mine.location = "Pune"
    let saved = await state.save(mine)
    XCTAssertNil(saved)
    XCTAssertNil(state.alert, "no alert that can only be dismissed")
    XCTAssertEqual(state.editConflictID, opened.id)

    let reloaded = await state.reloadAfterConflict(opened.id!)
    var fresh = try XCTUnwrap(reloaded)
    XCTAssertNil(state.editConflictID)
    XCTAssertEqual(fresh.notes, "changed elsewhere")
    fresh.location = "Pune"
    let again = await state.save(fresh)
    XCTAssertEqual(again?.location, "Pune")
    XCTAssertEqual(again?.notes, "changed elsewhere")
  }
}
