import XCTest

@testable import JobHunter

final class LegacyMigrationTests: XCTestCase {
  private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4])

  /// A legacy checkout: `db/job_tracker.db` and `uploads/`, with anomalies the real data can contain.
  private struct Legacy {
    let root: URL
    var database: URL { root.appendingPathComponent("db/job_tracker.db") }
    var uploads: URL { root.appendingPathComponent("uploads") }
  }

  private func makeLegacy(keepOpen: Bool = false) throws -> (Legacy, SQLiteDatabase?) {
    let legacy = Legacy(root: try makeTempDirectory().appendingPathComponent("job-hunter"))
    try FileManager.default.createDirectory(
      at: legacy.database.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
      at: legacy.uploads.appendingPathComponent("application_images/7"),
      withIntermediateDirectories: true)
    try png.write(to: legacy.uploads.appendingPathComponent("application_images/7/shot.png"))
    try Data("orphan".utf8).write(
      to: legacy.uploads.appendingPathComponent("application_images/7/unused.png"))

    var sql = "PRAGMA journal_mode=WAL;\n" + Schema.baselineDDL + "\n"
    for number in 1...21 {
      sql += "INSERT INTO migrations VALUES('\(String(format: "%03d", number))_step','x');\n"
    }
    sql +=
      "INSERT INTO migrations VALUES('\(Schema.legacyFinalMigration)','2026-08-16T04:43:48+05:30');\n"
    sql += "INSERT INTO app_metadata VALUES('schema_version','1','2026-08-16T04:43:48+05:30');\n"
    sql += """
      INSERT INTO applications(id,company,role_title,location,work_mode,source,jd_url,salary_min,
        salary_max,status,applied_date,notes,created_at,updated_at,job_description,inactive_at)
      VALUES(7,'Acme','Engineer','Pune','remote','linkedin','https://acme.test/1',0,2500000.5,
        'applied','2026-08-01','n','2026-08-16T04:43:48+05:30','2026-08-17T05:00:00+05:30','desc',NULL);
      INSERT INTO applications(id,company,role_title,work_mode,source,status,created_at,updated_at,inactive_at)
      VALUES(8,'','Blank company',NULL,NULL,'mystery','2026-08-16T04:43:48+05:30','2026-08-16T04:43:48+05:30',
        '2026-09-01T00:00:00+05:30');
      INSERT INTO applications(id,company,role_title,work_mode,source,status,created_at,updated_at)
      VALUES(30,'Freelance Co','Contract','freelance','upwork','closed','2026-08-16T04:43:48+05:30','2026-08-16T04:43:48+05:30');
      INSERT INTO application_events(id,application_id,event_type,occurred_at,note,metadata_json,created_at)
      VALUES(1,7,'created','2026-08-16T04:43:48+05:30',NULL,NULL,'2026-08-16T04:43:48+05:30');
      INSERT INTO application_events(id,application_id,event_type,occurred_at,note,metadata_json,created_at)
      VALUES(2,7,'follow_up_sent','2026-08-20','ping','{"channel":"email"}','2026-08-20T10:00:00+05:30');
      INSERT INTO application_events(id,application_id,event_type,occurred_at,note,metadata_json,created_at)
      VALUES(3,8,'removed_feature_event','2026-08-21',NULL,NULL,'2026-08-21T10:00:00+05:30');
      INSERT INTO application_images(id,application_id,original_filename,stored_path,content_type,size_bytes,caption,created_at,inactive_at)
      VALUES(1,7,'shot.png','application_images/7/shot.png','image/png',12,'cap','2026-08-16T04:43:48+05:30',NULL);
      INSERT INTO application_images(id,application_id,original_filename,stored_path,content_type,size_bytes,created_at,inactive_at)
      VALUES(2,7,'gone.png','application_images/7/gone.png','image/png',99,'2026-08-16T04:43:48+05:30','2026-09-01T00:00:00+05:30');
      INSERT INTO import_operations VALUES('tok','completed','/','{"created":1}','1786855428.1','2026-08-16T04:43:48+05:30');
      """
    let connection = try SQLiteDatabase(path: legacy.database)
    try connection.exec(sql)
    return (legacy, keepOpen ? connection : nil)
  }

  private func makePaths() throws -> AppPaths {
    AppPaths(root: try makeTempDirectory().appendingPathComponent("JobHunter"))
  }

  private func listing(_ folder: URL) -> [String] {
    let enumerator = FileManager.default.enumerator(atPath: folder.path)
    return (enumerator?.allObjects as? [String] ?? []).sorted()
  }

  // MARK: Fidelity

  func testEveryRowKeepsItsIdentityAndEveryColumnValue() async throws {
    let (legacy, _) = try makeLegacy()
    let paths = try makePaths()
    let report = try LegacyMigrationService(paths: paths).migrate(
      databaseURL: legacy.database, uploadsURL: legacy.uploads)

    XCTAssertTrue(report.isClean, "\(report.differences)")
    XCTAssertTrue(report.promoted)
    XCTAssertTrue(report.sourceUnchanged)
    XCTAssertEqual(
      report.tables.first { $0.table == "applications" },
      .init(table: "applications", source: 3, native: 3))
    XCTAssertEqual(
      report.tables.first { $0.table == "application_events" },
      .init(table: "application_events", source: 3, native: 3))
    XCTAssertEqual(
      report.tables.first { $0.table == "application_images" },
      .init(table: "application_images", source: 2, native: 2))

    let db = try AppDatabase(path: paths.database)
    let all = try await db.list(ApplicationFilter(visibility: .all, sort: .recentlyUpdated))
    XCTAssertEqual(Set(all.compactMap(\.id)), [7, 8, 30])
    let acme = try await db.application(id: 7)
    XCTAssertEqual(acme?.salaryMin, 0, "salary zero must stay zero")
    XCTAssertEqual(acme?.salaryMax, 2_500_000.5)
    XCTAssertEqual(acme?.createdAt, "2026-08-16T04:43:48+05:30")
    XCTAssertEqual(acme?.updatedAt, "2026-08-17T05:00:00+05:30")
    XCTAssertEqual(acme?.appliedDate, "2026-08-01")
    XCTAssertEqual(acme?.jdURL, "https://acme.test/1")

    let events = try await db.events(for: 7)
    XCTAssertEqual(events.map(\.eventType), ["follow_up_sent", "created"])
    XCTAssertEqual(events.first?.metadataJSON, "{\"channel\":\"email\"}")
    XCTAssertEqual(events.first?.occurredAt, "2026-08-20", "date-only history keeps its precision")
    let images = try await db.images(for: 7)
    XCTAssertEqual(
      images.map(\.storedPath), ["application_images/7/shot.png", "application_images/7/gone.png"])
    XCTAssertEqual(images.first?.caption, "cap")
    XCTAssertNotNil(images.last?.inactiveAt, "an inactive screenshot stays inactive")
  }

  func testHistoricalAnomaliesAreKeptNotRepaired() async throws {
    let (legacy, _) = try makeLegacy()
    let paths = try makePaths()
    let report = try LegacyMigrationService(paths: paths).migrate(
      databaseURL: legacy.database, uploadsURL: legacy.uploads)
    XCTAssertTrue(report.warnings.contains { $0.contains("no company") })
    XCTAssertTrue(report.unknownValues.contains { $0.contains("status \"mystery\"") })
    XCTAssertEqual(report.inactiveApplications, 1)

    let raw = try SQLiteDatabase(path: paths.database)
    let row = try XCTUnwrap(
      try raw.rows(
        "SELECT company,status,work_mode,source,inactive_at FROM applications WHERE id=8"
      ).first)
    XCTAssertEqual(row.string(0), "")
    XCTAssertEqual(row.string(1), "mystery", "unknown status text must not be rewritten")
    XCTAssertNil(row.string(2))
    XCTAssertNil(row.string(3))
    XCTAssertEqual(row.string(4), "2026-09-01T00:00:00+05:30", "an inactive record stays inactive")
    let removed = try raw.rows("SELECT event_type FROM application_events WHERE id=3").first?
      .string(0)
    XCTAssertEqual(removed, "removed_feature_event", "events from removed features stay readable")
  }

  func testLegacyLedgerIsPreservedAndNativeStepsAreAdded() throws {
    let (legacy, _) = try makeLegacy()
    let paths = try makePaths()
    _ = try LegacyMigrationService(paths: paths).migrate(
      databaseURL: legacy.database, uploadsURL: legacy.uploads)
    let raw = try SQLiteDatabase(path: paths.database)
    let ledger = try Schema.appliedMigrations(raw)
    XCTAssertTrue(ledger.contains("001_step"))
    XCTAssertTrue(ledger.contains(Schema.legacyFinalMigration))
    XCTAssertTrue(ledger.contains("native_002_add_application_revision"))
    XCTAssertEqual(
      try raw.rows("SELECT value FROM app_metadata WHERE key='schema_version'").first?.string(0),
      "1")
    XCTAssertEqual(try raw.rows("SELECT token FROM import_operations").first?.string(0), "tok")
  }

  func testPromotedStoreIsFullyUsable() async throws {
    let (legacy, _) = try makeLegacy()
    let paths = try makePaths()
    _ = try LegacyMigrationService(paths: paths).migrate(
      databaseURL: legacy.database, uploadsURL: legacy.uploads)
    let db = try AppDatabase(path: paths.database)
    let stored = try await db.application(id: 7)
    var acme = try XCTUnwrap(stored)
    acme.notes = "edited natively"
    acme.status = .techRound
    let saved = try await db.update(acme)
    XCTAssertEqual(saved.revision, 1)
    let created = try await db.create(Application(company: "New", roleTitle: "R"))
    XCTAssertGreaterThan(created.id!, 30, "new ids continue after the highest legacy id")
    let metrics = try await db.dashboardMetrics()
    XCTAssertEqual(metrics.total, 2, "inactive (8) and freelance (30) stay out of the totals")
  }

  // MARK: Files

  func testUploadsAreCopiedWithLegacyRelativePathsAndOddFilesReported() throws {
    let (legacy, _) = try makeLegacy()
    let paths = try makePaths()
    let report = try LegacyMigrationService(paths: paths).migrate(
      databaseURL: legacy.database, uploadsURL: legacy.uploads)
    let copied = paths.attachments.appendingPathComponent("application_images/7/shot.png")
    XCTAssertEqual(try Data(contentsOf: copied), png)
    XCTAssertEqual(report.attachmentFilesCopied, 2)
    XCTAssertEqual(report.referencedImages, 2)
    XCTAssertEqual(report.missingFiles, ["application_images/7/gone.png"])
    XCTAssertEqual(report.unreferencedFiles, ["application_images/7/unused.png"])
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: paths.attachments.appendingPathComponent("application_images/7/unused.png").path),
      "an unreferenced file is kept, never deleted")
  }

  func testMigratingWithoutAnUploadsFolderStillWorks() throws {
    let (legacy, _) = try makeLegacy()
    let paths = try makePaths()
    let report = try LegacyMigrationService(paths: paths).migrate(
      databaseURL: legacy.database, uploadsURL: nil)
    XCTAssertTrue(report.isClean)
    XCTAssertEqual(report.missingFiles.count, 2)
    XCTAssertTrue(FileManager.default.fileExists(atPath: paths.attachments.path))
  }

  func testUploadsFolderIsGuessedFromTheLegacyLayout() throws {
    let (legacy, _) = try makeLegacy()
    XCTAssertEqual(
      LegacyMigrationService.guessUploads(for: legacy.database)?.resolvingSymlinksInPath(),
      legacy.uploads.resolvingSymlinksInPath())
    let lone = try makeTempDirectory().appendingPathComponent("elsewhere/x.db")
    XCTAssertNil(LegacyMigrationService.guessUploads(for: lone))
  }

  // MARK: The original is never touched

  func testTheOriginalDatabaseAndFolderAreLeftExactlyAsFound() throws {
    let (legacy, _) = try makeLegacy()
    let before = (
      hash: try Checksum.sha256(of: legacy.database), tree: listing(legacy.root),
      uploadHashes: try listing(legacy.uploads).filter { $0.hasSuffix(".png") }.map {
        try Checksum.sha256(of: legacy.uploads.appendingPathComponent($0))
      }
    )
    let paths = try makePaths()
    _ = try LegacyMigrationService(paths: paths).migrate(
      databaseURL: legacy.database, uploadsURL: legacy.uploads)
    XCTAssertEqual(try Checksum.sha256(of: legacy.database), before.hash)
    XCTAssertEqual(
      listing(legacy.root), before.tree, "no file may be added to or removed from the original")
    let after = try listing(legacy.uploads).filter { $0.hasSuffix(".png") }.map {
      try Checksum.sha256(of: legacy.uploads.appendingPathComponent($0))
    }
    XCTAssertEqual(after, before.uploadHashes)
  }

  func testRowsStillInTheWriteAheadLogAreIncludedAndFlagged() throws {
    let (legacy, open) = try makeLegacy(keepOpen: true)
    let connection = try XCTUnwrap(open)
    try connection.exec(
      """
      INSERT INTO applications(id,company,role_title,created_at,updated_at)
      VALUES(99,'WalOnly','R','2026-10-01T00:00:00+05:30','2026-10-01T00:00:00+05:30');
      """)
    XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.database.path + "-wal"))
    let paths = try makePaths()
    let report = try LegacyMigrationService(paths: paths).migrate(
      databaseURL: legacy.database, uploadsURL: legacy.uploads)
    XCTAssertTrue(report.isClean, "\(report.differences)")
    XCTAssertTrue(report.warnings.contains { $0.contains("write-ahead log") })
    let raw = try SQLiteDatabase(path: paths.database)
    XCTAssertEqual(
      try raw.rows("SELECT company FROM applications WHERE id=99").first?.string(0), "WalOnly")
    withExtendedLifetime(connection) {}
  }

  // MARK: Refusals

  func testAnOlderLegacyGenerationIsRefusedAndNothingChanges() async throws {
    let legacy = Legacy(root: try makeTempDirectory().appendingPathComponent("job-hunter"))
    try FileManager.default.createDirectory(
      at: legacy.database.deletingLastPathComponent(), withIntermediateDirectories: true)
    try makeRawDatabase(
      at: legacy.database,
      """
      CREATE TABLE migrations(name TEXT PRIMARY KEY, applied_at TEXT NOT NULL);
      INSERT INTO migrations VALUES('001_create_applications','x');
      CREATE TABLE applications(id INTEGER PRIMARY KEY, company TEXT);
      CREATE TABLE application_events(id INTEGER PRIMARY KEY);
      CREATE TABLE application_images(id INTEGER PRIMARY KEY);
      """)
    let paths = try makePaths()
    XCTAssertThrowsError(
      try LegacyMigrationService(paths: paths).migrate(
        databaseURL: legacy.database, uploadsURL: nil)
    ) { error in
      guard case LegacyMigrationError.unsupportedGeneration = error else {
        return XCTFail("\(error)")
      }
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: paths.database.path))
  }

  /// A failed run keeps its source snapshot as evidence, but not its working copies.
  func testAFailedRunKeepsOnlyTheSourceSnapshot() throws {
    let (legacy, _) = try makeLegacy()
    let unreadable = legacy.uploads.appendingPathComponent("application_images/7/locked.png")
    try Data("x".utf8).write(to: unreadable)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable.path)
    addTeardownBlock {
      try? FileManager.default.setAttributes(
        [.posixPermissions: 0o644], ofItemAtPath: unreadable.path)
    }
    let paths = try makePaths()
    XCTAssertThrowsError(
      try LegacyMigrationService(paths: paths).migrate(
        databaseURL: legacy.database, uploadsURL: legacy.uploads))
    let runs = try FileManager.default.contentsOfDirectory(atPath: paths.staging.path)
      .filter { $0.hasPrefix("legacy-") }
    XCTAssertEqual(runs.count, 1)
    let kept = try FileManager.default.contentsOfDirectory(
      atPath: paths.staging.appendingPathComponent(runs[0]).path)
    XCTAssertEqual(kept, ["source-snapshot.sqlite"])
    XCTAssertFalse(FileManager.default.fileExists(atPath: paths.database.path))
  }

  func testAFileThatIsNotADatabaseIsRefused() throws {
    let file = try makeTempDirectory().appendingPathComponent("notes.db")
    try Data("this is plainly not sqlite".utf8).write(to: file)
    let paths = try makePaths()
    XCTAssertThrowsError(
      try LegacyMigrationService(paths: paths).migrate(databaseURL: file, uploadsURL: nil))
    XCTAssertFalse(FileManager.default.fileExists(atPath: paths.database.path))
  }

  func testAMissingDatabaseIsReportedClearly() throws {
    let paths = try makePaths()
    XCTAssertThrowsError(
      try LegacyMigrationService(paths: paths).migrate(
        databaseURL: paths.root.appendingPathComponent("nope.db"), uploadsURL: nil)
    ) { error in
      guard case LegacyMigrationError.databaseMissing = error else { return XCTFail("\(error)") }
    }
  }

  func testAnExistingNativeStoreIsMovedAsideNeverDeleted() async throws {
    let (legacy, _) = try makeLegacy()
    let paths = try makePaths()
    do {
      let existing = try AppDatabase(path: paths.database)
      _ = try await existing.create(Application(company: "KeepMe", roleTitle: "R"))
      try await existing.checkpoint()
    }
    try FileManager.default.createDirectory(
      at: paths.attachments, withIntermediateDirectories: true)
    try Data("mine".utf8).write(to: paths.attachments.appendingPathComponent("mine.png"))

    let report = try LegacyMigrationService(paths: paths).migrate(
      databaseURL: legacy.database, uploadsURL: legacy.uploads)
    let previous = try XCTUnwrap(report.previousStore.map(URL.init(fileURLWithPath:)))
    let kept = try SQLiteDatabase(path: previous.appendingPathComponent("job-hunter.sqlite"))
    XCTAssertEqual(try kept.rows("SELECT company FROM applications").first?.string(0), "KeepMe")
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: previous.appendingPathComponent("Attachments/mine.png").path))
    let db = try AppDatabase(path: paths.database)
    let migrated = try await db.list(ApplicationFilter(visibility: .all, sort: .recentlyUpdated)).count
    XCTAssertEqual(migrated, 3)
  }

  func testTheReportIsSavedAsJSON() throws {
    let (legacy, _) = try makeLegacy()
    let paths = try makePaths()
    let report = try LegacyMigrationService(paths: paths).migrate(
      databaseURL: legacy.database, uploadsURL: legacy.uploads)
    let file = try XCTUnwrap(report.reportFile.map(URL.init(fileURLWithPath:)))
    XCTAssertTrue(file.path.hasPrefix(paths.migrationReports.path))
    let decoded = try JSONDecoder().decode(LegacyMigrationReport.self, from: Data(contentsOf: file))
    XCTAssertEqual(decoded.sourceDatabaseSHA256, try Checksum.sha256(of: legacy.database))
    XCTAssertTrue(decoded.promoted)
  }

  // MARK: Real data (opt-in)

  /// Runs only when `JOBHUNTER_LEGACY_DB` names the original Docker app's database, so a plain
  /// `swift test` never reads real data. It is only read: the migration copies it first and proves it did
  /// not change. The expected numbers below are those of the final legacy snapshot (2026-10-26, 150
  /// applications); a database that changed since then fails them.
  func testTheRealLegacyDatabaseMigratesWithNoUnexplainedDifferences() async throws {
    let path = ProcessInfo.processInfo.environment["JOBHUNTER_LEGACY_DB"] ?? ""
    try XCTSkipIf(path.isEmpty, "set JOBHUNTER_LEGACY_DB to run against the original database")
    let realDatabase = URL(fileURLWithPath: path)
    try XCTSkipUnless(
      FileManager.default.fileExists(atPath: realDatabase.path), "\(path) does not exist")
    let uploads = LegacyMigrationService.guessUploads(for: realDatabase)
    let sourceBefore = try Checksum.sha256(of: realDatabase)
    let paths = try makePaths()

    let report = try LegacyMigrationService(paths: paths).migrate(
      databaseURL: realDatabase, uploadsURL: uploads)

    XCTAssertTrue(report.isClean, "\(report.differences)")
    XCTAssertTrue(report.sourceUnchanged)
    XCTAssertEqual(
      try Checksum.sha256(of: realDatabase), sourceBefore, "the original must not change")
    for table in report.tables { XCTAssertEqual(table.source, table.native, table.table) }

    // Dashboard parity. The expected numbers were produced by the legacy app's own
    // `dashboard_metrics()` and `stats_for_api()` run on a copy of this database.
    let db = try AppDatabase(path: paths.database)
    var calendar = Calendar.mondayFirst
    calendar.timeZone = TimeZone(identifier: "UTC")!
    func day(_ y: Int, _ m: Int, _ d: Int) -> Date {
      calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }
    let weeks: [(Date, Int, String, String)] = [
      (day(2026, 7, 29), 27, "2026-07-27", "2026-08-02"),
      (day(2026, 8, 2), 27, "2026-07-27", "2026-08-02"),  // a Sunday belongs to the week it ends
      (day(2026, 8, 3), 13, "2026-08-03", "2026-08-09"),  // a Monday starts a new week
      (day(2026, 8, 9), 13, "2026-08-03", "2026-08-09"),
      (day(2026, 8, 10), 0, "2026-08-10", "2026-08-16"),
      (day(2026, 10, 28), 0, "2026-10-26", "2026-11-01"),
    ]
    do {
      for (today, submitted, start, end) in weeks {
        let metrics = try await db.dashboardMetrics(today: today, calendar: calendar)
        XCTAssertEqual(metrics.weeklySubmitted, submitted, "week of \(start)")
        XCTAssertEqual(metrics.weekStart, start)
        XCTAssertEqual(metrics.weekEnd, end)
      }
      let metrics = try await db.dashboardMetrics(today: day(2026, 10, 28), calendar: calendar)
      XCTAssertEqual(metrics.total, 148)
      XCTAssertEqual(metrics.active, 26)
      XCTAssertEqual(metrics.rejected, 10)
      XCTAssertEqual(metrics.closed, 110)
      XCTAssertEqual(metrics.interviewing, 3)
      XCTAssertEqual(metrics.applied, 148)
      XCTAssertEqual(metrics.weeklyTarget, 25)
      func pairs(_ rows: [CountRow]) -> [String] { rows.map { "\($0.label)=\($0.count)" } }
      XCTAssertEqual(
        pairs(metrics.statusBreakdown),
        ["closed=110", "applied=23", "rejected=10", "hr_screen=2", "withdrawn=2", "tech_round=1"])
      XCTAssertEqual(
        pairs(metrics.sourceBreakdown),
        ["linkedin=106", "naukri=33", "recruiter=4", "job_board=3", "referral=2"])
      XCTAssertEqual(pairs(metrics.workModeBreakdown), ["onsite=59", "hybrid=31", "remote=29"])
      XCTAssertEqual(
        Array(pairs(metrics.locationBreakdown).prefix(8)),
        [
          "Bengaluru=76", "Remote=21", "Hyderabad=13", "Gurugram=8", "Mumbai=7", "Noida=6",
          "Chennai=4", "Delhi=3",
        ])
    }
    let counts = Dictionary(uniqueKeysWithValues: report.tables.map { ($0.table, $0.native) })
    print(
      "REAL MIGRATION counts:", counts, "files copied:", report.attachmentFilesCopied,
      "missing:", report.missingFiles.count, "unreferenced:", report.unreferencedFiles.count,
      "warnings:", report.warnings)
  }
}
