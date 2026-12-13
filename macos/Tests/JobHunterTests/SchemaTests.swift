import XCTest

@testable import JobHunter

final class SchemaTests: XCTestCase {
  private func columns(_ db: SQLiteDatabase, _ table: String) throws -> Set<String> {
    Set(try db.rows("PRAGMA table_info(\(table))").compactMap { $0.string(1) })
  }

  func testFreshStoreMatchesLegacyLayoutPlusNativeColumns() throws {
    let url = try makeTempDirectory().appendingPathComponent("fresh.sqlite")
    _ = try AppDatabase(path: url)
    let raw = try SQLiteDatabase(path: url, readOnly: true)
    XCTAssertTrue(
      try columns(raw, "application_images").isSuperset(of: [
        "original_filename", "stored_path", "content_type", "size_bytes", "caption", "sha256",
      ]))
    XCTAssertTrue(
      try columns(raw, "application_events").isSuperset(of: ["occurred_at", "metadata_json"]))
    XCTAssertTrue(try columns(raw, "applications").isSuperset(of: ["inactive_at", "revision"]))
    XCTAssertEqual(try columns(raw, "migrations"), ["name", "applied_at"])
    XCTAssertTrue(try columns(raw, "app_metadata").contains("updated_at"))
    XCTAssertFalse(try columns(raw, "import_operations").isEmpty)
    let ledger = try Schema.appliedMigrations(raw)
    XCTAssertTrue(
      ledger.isSuperset(of: [
        "native_000_baseline", "native_001_add_image_sha256",
        "native_002_add_application_revision",
      ]))
  }

  func testReopeningDoesNotReapplyStepsOrLoseData() async throws {
    let url = try makeTempDirectory().appendingPathComponent("reopen.sqlite")
    do {
      let db = try AppDatabase(path: url)
      _ = try await db.create(Application(company: "Keep", roleTitle: "Me"))
    }
    let db = try AppDatabase(path: url)
    let records = try await db.list()
    XCTAssertEqual(records.map(\.company), ["Keep"])
  }

  /// A legacy snapshot (migration ledger 001–022, legacy timestamps, anomalies) must open as-is.
  func testLegacySnapshotOpensAndKeepsItsLedgerAndRows() async throws {
    let url = try makeTempDirectory().appendingPathComponent("legacy.sqlite")
    var statements = Schema.baselineDDL + "\n"
    for number in 1...22 {
      statements +=
        "INSERT INTO migrations VALUES('\(String(format: "%03d", number))_legacy_step','x');\n"
    }
    statements += "INSERT INTO migrations VALUES('\(Schema.legacyFinalMigration)','x');\n"
    statements += """
      INSERT INTO applications(id,company,role_title,location,work_mode,source,status,applied_date,
        created_at,updated_at,inactive_at,salary_min)
      VALUES(7,'Acme','Engineer','Remote','remote','linkedin','applied','2026-08-01',
        '2026-08-16T04:43:48+05:30','2026-08-16T04:43:48+05:30',NULL,0);
      INSERT INTO applications(id,company,role_title,work_mode,source,status,created_at,updated_at)
      VALUES(8,'','Blank company',NULL,NULL,'mystery','2026-08-16T04:43:48+05:30','2026-08-16T04:43:48+05:30');
      INSERT INTO application_events(id,application_id,event_type,occurred_at,note,metadata_json,created_at)
      VALUES(1,7,'note_added','2026-08-02','hello','{"k":1}','2026-08-16T04:43:48+05:30');
      INSERT INTO application_images(id,application_id,original_filename,stored_path,content_type,size_bytes,created_at)
      VALUES(1,7,'shot.png','uploads/shot.png','image/png',12,'2026-08-16T04:43:48+05:30');
      """
    // Remove the baseline marker so this fixture looks like a real legacy file.
    try makeRawDatabase(at: url, statements)
    let raw = try SQLiteDatabase(path: url)
    try raw.exec("DELETE FROM migrations WHERE name LIKE 'native_%'")

    let db = try AppDatabase(path: url)
    let records = try await db.list(ApplicationFilter(visibility: .all, sort: .recentlyUpdated))
    XCTAssertEqual(records.map(\.id), [Int64(8), Int64(7)])
    let acme = try await db.application(id: 7)
    XCTAssertEqual(acme?.salaryMin, 0)
    XCTAssertEqual(acme?.createdAt, "2026-08-16T04:43:48+05:30")
    let anomaly = try await db.application(id: 8)
    XCTAssertEqual(anomaly?.company, "")
    XCTAssertEqual(anomaly?.workMode, .unknown)
    let events = try await db.events(for: 7)
    XCTAssertEqual(events.first?.metadataJSON, "{\"k\":1}")
    XCTAssertEqual(events.first?.occurredAt, "2026-08-02")
    let images = try await db.images(for: 7)
    XCTAssertEqual(images.first?.storedPath, "uploads/shot.png")
    XCTAssertNil(images.first?.sha256)

    let check = try SQLiteDatabase(path: url, readOnly: true)
    let ledger = try Schema.appliedMigrations(check)
    XCTAssertTrue(ledger.contains("001_legacy_step"))
    XCTAssertTrue(ledger.contains("native_001_add_image_sha256"))
  }

  func testOlderLegacyGenerationIsRefusedAndLeftUntouched() throws {
    let url = try makeTempDirectory().appendingPathComponent("old.sqlite")
    try makeRawDatabase(
      at: url,
      """
      CREATE TABLE migrations(name TEXT PRIMARY KEY, applied_at TEXT NOT NULL);
      INSERT INTO migrations VALUES('001_create_applications','x');
      CREATE TABLE applications(id INTEGER PRIMARY KEY, company TEXT NOT NULL, role_title TEXT NOT NULL,
        created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
      """)
    let before = try Data(contentsOf: url)
    XCTAssertThrowsError(try AppDatabase(path: url)) { error in
      guard case DatabaseError.unsupportedSchema = error else {
        return XCTFail("Wrong error \(error)")
      }
    }
    let raw = try SQLiteDatabase(path: url, readOnly: true)
    XCTAssertFalse(try columns(raw, "applications").contains("revision"))
    XCTAssertEqual(try Schema.appliedMigrations(raw), ["001_create_applications"])
    XCTAssertEqual(try Data(contentsOf: url), before, "A refused database must not be modified")
  }

  /// The first native build used `migrations(version INTEGER)` and different column names.
  func testFirstNativeBuildStoreIsUpgradedWithoutLosingRows() async throws {
    let url = try makeTempDirectory().appendingPathComponent("v0.sqlite")
    try makeRawDatabase(
      at: url,
      """
      PRAGMA foreign_keys=ON;
      CREATE TABLE migrations(version INTEGER PRIMARY KEY, applied_at TEXT NOT NULL);
      CREATE TABLE applications(id INTEGER PRIMARY KEY AUTOINCREMENT, company TEXT NOT NULL,
        role_title TEXT NOT NULL, location TEXT, work_mode TEXT NOT NULL DEFAULT 'unknown',
        source TEXT NOT NULL DEFAULT 'other', jd_url TEXT, salary_min REAL, salary_max REAL,
        status TEXT NOT NULL DEFAULT 'saved', job_description TEXT, applied_date TEXT, notes TEXT,
        created_at TEXT NOT NULL, updated_at TEXT NOT NULL, inactive_at TEXT);
      CREATE TABLE application_events(id INTEGER PRIMARY KEY AUTOINCREMENT,
        application_id INTEGER NOT NULL REFERENCES applications(id) ON DELETE CASCADE,
        event_type TEXT NOT NULL, note TEXT, created_at TEXT NOT NULL);
      CREATE TABLE application_images(id INTEGER PRIMARY KEY AUTOINCREMENT,
        application_id INTEGER NOT NULL REFERENCES applications(id) ON DELETE CASCADE,
        relative_path TEXT NOT NULL, original_name TEXT NOT NULL, mime_type TEXT NOT NULL,
        byte_count INTEGER NOT NULL, sha256 TEXT NOT NULL, created_at TEXT NOT NULL, inactive_at TEXT);
      CREATE TABLE app_metadata(key TEXT PRIMARY KEY, value TEXT NOT NULL);
      CREATE INDEX idx_applications_updated ON applications(updated_at);
      INSERT INTO applications(id,company,role_title,created_at,updated_at)
        VALUES(3,'Old','Native','2026-10-25T10:00:00Z','2026-10-25T10:00:00Z');
      INSERT INTO application_events(application_id,event_type,note,created_at)
        VALUES(3,'created',NULL,'2026-10-25T10:00:00Z');
      INSERT INTO application_images(application_id,relative_path,original_name,mime_type,byte_count,sha256,created_at)
        VALUES(3,'3/x.png','x.png','image/png',5,'deadbeef','2026-10-25T10:00:00Z');
      INSERT INTO app_metadata VALUES('k','v');
      """)
    let db = try AppDatabase(path: url)
    let records = try await db.list()
    XCTAssertEqual(records.map(\.company), ["Old"])
    let events = try await db.events(for: 3)
    XCTAssertEqual(events.map(\.eventType), ["created"])
    XCTAssertEqual(events.first?.occurredAt, "2026-10-25T10:00:00Z")
    let images = try await db.images(for: 3)
    XCTAssertEqual(images.first?.storedPath, "3/x.png")
    XCTAssertEqual(images.first?.originalFilename, "x.png")
    XCTAssertEqual(images.first?.sha256, "deadbeef")
    let raw = try SQLiteDatabase(path: url, readOnly: true)
    XCTAssertEqual(try columns(raw, "migrations"), ["name", "applied_at"])
    XCTAssertTrue(try raw.rows("SELECT name FROM sqlite_schema WHERE name LIKE 'v0_%'").isEmpty)
  }
}
