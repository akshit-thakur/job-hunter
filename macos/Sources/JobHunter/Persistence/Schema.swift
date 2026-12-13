import Foundation

/// Schema management (SRS DB-01, DB-02).
///
/// The native store uses the *legacy* JobHunter table layout so a legacy snapshot opens directly.
/// Native-only changes are small additive steps recorded in the same `migrations` ledger under a
/// `native_` prefix, leaving the legacy 001–022 history untouched.
enum Schema {
  static let legacyFinalMigration = "022_create_import_operations"
  static let nativeBaseline = "native_000_baseline"

  /// Legacy logical DDL from ARCHIVAL.md §5.1, consolidated through migration 022.
  static let baselineDDL = """
    CREATE TABLE app_metadata (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL,
        updated_at TEXT NOT NULL
    );
    CREATE TABLE migrations (
        name TEXT PRIMARY KEY,
        applied_at TEXT NOT NULL
    );
    CREATE TABLE applications (
        id INTEGER PRIMARY KEY,
        company TEXT NOT NULL,
        role_title TEXT NOT NULL,
        location TEXT,
        work_mode TEXT DEFAULT 'unknown',
        source TEXT DEFAULT 'other',
        jd_url TEXT,
        salary_min REAL,
        salary_max REAL,
        status TEXT DEFAULT 'saved',
        applied_date TEXT,
        notes TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        job_description TEXT,
        inactive_at TEXT
    );
    CREATE TABLE application_events (
        id INTEGER PRIMARY KEY,
        application_id INTEGER NOT NULL,
        event_type TEXT NOT NULL,
        occurred_at TEXT NOT NULL,
        note TEXT,
        metadata_json TEXT,
        created_at TEXT NOT NULL,
        FOREIGN KEY (application_id) REFERENCES applications(id) ON DELETE CASCADE
    );
    CREATE TABLE application_images (
        id INTEGER PRIMARY KEY,
        application_id INTEGER NOT NULL,
        original_filename TEXT NOT NULL,
        stored_path TEXT NOT NULL UNIQUE,
        content_type TEXT NOT NULL,
        size_bytes INTEGER NOT NULL,
        caption TEXT,
        created_at TEXT NOT NULL,
        inactive_at TEXT,
        FOREIGN KEY (application_id) REFERENCES applications(id) ON DELETE CASCADE
    );
    CREATE TABLE import_operations (
        token TEXT PRIMARY KEY,
        status TEXT NOT NULL,
        return_to TEXT NOT NULL,
        result_json TEXT,
        created_at TEXT NOT NULL,
        completed_at TEXT
    );
    CREATE INDEX idx_applications_status ON applications(status);
    CREATE INDEX idx_applications_source ON applications(source);
    CREATE INDEX idx_applications_work_mode ON applications(work_mode);
    CREATE INDEX idx_applications_applied_date ON applications(applied_date);
    CREATE INDEX idx_applications_inactive_at ON applications(inactive_at);
    CREATE INDEX idx_application_events_application_id
        ON application_events(application_id, occurred_at DESC);
    CREATE INDEX idx_application_events_event_type
        ON application_events(event_type, occurred_at DESC);
    CREATE INDEX idx_application_images_application_id
        ON application_images(application_id, created_at DESC);
    CREATE INDEX idx_application_images_inactive_at ON application_images(inactive_at);
    """

  /// Additive native steps applied after the legacy baseline. Never edit an applied step; append a new one.
  static let nativeSteps: [(name: String, sql: String)] = [
    ("native_001_add_image_sha256", "ALTER TABLE application_images ADD COLUMN sha256 TEXT"),
    (
      "native_002_add_application_revision",
      "ALTER TABLE applications ADD COLUMN revision INTEGER NOT NULL DEFAULT 0"
    ),
  ]

  static func prepare(_ db: SQLiteDatabase) throws {
    // Inspect before changing anything, so a refused database is left byte-for-byte untouched.
    try db.exec("PRAGMA foreign_keys=ON;")
    let tables = Set(
      try db.rows("SELECT name FROM sqlite_schema WHERE type='table'").compactMap { $0.string(0) })

    let isFresh = !tables.contains("applications") && !tables.contains("migrations")
    if isFresh && !tables.isEmpty {
      throw DatabaseError.unsupportedSchema(
        "This file is a database, but not a JobHunter one. Nothing was changed.")
    }
    let isPreLedger = try !isFresh && isPreLedgerNativeStore(db, tables: tables)
    if !isFresh && !isPreLedger {
      let ledger = try appliedMigrations(db)
      guard ledger.contains(legacyFinalMigration) || ledger.contains(nativeBaseline) else {
        throw DatabaseError.unsupportedSchema(
          "This database comes from an older JobHunter schema (missing migration "
            + "\(legacyFinalMigration)). Open it with the original JobHunter first. "
            + "Nothing was changed.")
      }
    }

    try db.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;")
    if isFresh {
      try db.transaction {
        try db.exec(baselineDDL)
        try record(nativeBaseline, in: db)
      }
    } else if isPreLedger {
      try upgradePreLedgerNativeStore(db)
    }
    try applyNativeSteps(db)
  }

  static func appliedMigrations(_ db: SQLiteDatabase) throws -> Set<String> {
    Set(try db.rows("SELECT name FROM migrations").compactMap { $0.string(0) })
  }

  private static func record(_ name: String, in db: SQLiteDatabase) throws {
    try db.run(
      "INSERT OR IGNORE INTO migrations(name, applied_at) VALUES(?, ?)", [name, Timestamp.now()])
  }

  private static func applyNativeSteps(_ db: SQLiteDatabase) throws {
    let applied = try appliedMigrations(db)
    for step in nativeSteps where !applied.contains(step.name) {
      try db.transaction {
        try db.exec(step.sql)
        try record(step.name, in: db)
      }
    }
  }

  // MARK: Stores created by the first native build

  /// The first native build kept `migrations(version INTEGER)` and used different column names.
  private static func isPreLedgerNativeStore(_ db: SQLiteDatabase, tables: Set<String>) throws
    -> Bool
  {
    guard tables.contains("migrations") else { return false }
    let columns = try db.rows("PRAGMA table_info(migrations)").compactMap { $0.string(1) }
    return columns.contains("version")
  }

  /// Rebuilds the old native tables into the legacy-shaped layout, copying every row, in one transaction.
  private static func upgradePreLedgerNativeStore(_ db: SQLiteDatabase) throws {
    try db.transaction {
      for table in [
        "application_images", "application_events", "applications", "app_metadata", "migrations",
      ] {
        try db.exec("ALTER TABLE \(table) RENAME TO v0_\(table)")
      }
      try db.exec(baselineDDL)
      try record(nativeBaseline, in: db)
      try applyNativeSteps(db)
      let now = Timestamp.now()
      try db.exec(
        """
        INSERT INTO applications(id, company, role_title, location, work_mode, source, jd_url,
          salary_min, salary_max, status, job_description, applied_date, notes, created_at,
          updated_at, inactive_at)
        SELECT id, company, role_title, location, work_mode, source, jd_url, salary_min,
          salary_max, status, job_description, applied_date, notes, created_at, updated_at,
          inactive_at FROM v0_applications;
        INSERT INTO application_events(id, application_id, event_type, occurred_at, note,
          metadata_json, created_at)
        SELECT id, application_id, event_type, created_at, note, NULL, created_at
          FROM v0_application_events;
        INSERT INTO application_images(id, application_id, original_filename, stored_path,
          content_type, size_bytes, caption, created_at, inactive_at, sha256)
        SELECT id, application_id, original_name, relative_path, mime_type, byte_count, NULL,
          created_at, inactive_at, sha256 FROM v0_application_images;
        INSERT INTO app_metadata(key, value, updated_at)
        SELECT key, value, '\(now)' FROM v0_app_metadata;
        DROP TABLE v0_application_images;
        DROP TABLE v0_application_events;
        DROP TABLE v0_applications;
        DROP TABLE v0_app_metadata;
        DROP TABLE v0_migrations;
        """)
    }
  }
}
