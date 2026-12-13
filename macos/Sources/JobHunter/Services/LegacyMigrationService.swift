import Foundation

/// What a legacy migration found and did. It is saved as JSON in `MigrationReports/` for every run.
public struct LegacyMigrationReport: Codable, Sendable {
  public struct TableCount: Codable, Sendable, Equatable {
    public let table: String
    public let source: Int
    public let native: Int
  }

  public var createdAt = Timestamp.now()
  public var sourceDatabase = ""
  public var sourceUploads: String?
  public var sourceDatabaseSHA256 = ""
  public var sourceUnchanged = false
  public var tables: [TableCount] = []
  public var statusDistribution: [String: Int] = [:]
  public var inactiveApplications = 0
  public var attachmentFilesCopied = 0
  public var referencedImages = 0
  /// Image rows whose file is not in the uploads folder. The rows are kept as they are.
  public var missingFiles: [String] = []
  /// Files in the uploads folder that no image row mentions. They are copied and kept.
  public var unreferencedFiles: [String] = []
  /// Values the native app has no name for (a status, source or work mode). Stored text is not changed.
  public var unknownValues: [String] = []
  public var warnings: [String] = []
  /// Anything that did not match between the legacy copy and the migrated store. Empty means reconciled.
  public var differences: [String] = []
  public var promoted = false
  public var previousStore: String?
  public var reportFile: String?

  public var isClean: Bool { differences.isEmpty }
}

public enum LegacyMigrationError: LocalizedError {
  case databaseMissing
  case notALegacyDatabase(String)
  case unsupportedGeneration
  case reconciliationFailed(LegacyMigrationReport)

  public var errorDescription: String? {
    switch self {
    case .databaseMissing: "The selected legacy database could not be found."
    case .notALegacyDatabase(let detail): "That file is not a JobHunter database. \(detail)"
    case .unsupportedGeneration:
      "This legacy database is from an older JobHunter version. Start the original app once so it "
        + "upgrades the database, then migrate again. Nothing was changed."
    case .reconciliationFailed(let report):
      "The migrated copy did not match the original (\(report.differences.count) differences), so "
        + "nothing was imported. Your current data is untouched. See \(report.reportFile ?? "the migration report")."
    }
  }
}

/// Copies an existing Docker-era JobHunter store into the native app (SRS DB-02, 9.3).
///
/// The original is only ever read. Everything happens on a private copy in `Staging/`, the copy is
/// reconciled against the original field by field, and only a clean result replaces the live store.
public struct LegacyMigrationService: Sendable {
  public let paths: AppPaths
  public init(paths: AppPaths) { self.paths = paths }

  /// Where the Import panel starts: `JOBHUNTER_LEGACY_DB` when set, else the last known checkout of the
  /// Docker version. `nil` when neither exists, so the panel opens wherever it last was.
  public static func suggestedDatabase(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
  ) -> URL? {
    var candidates = [URL]()
    if let override = environment["JOBHUNTER_LEGACY_DB"], !override.isEmpty {
      candidates.append(URL(fileURLWithPath: override))
    }
    candidates.append(home.appendingPathComponent("Codes/_maintained/job-hunter/db/job_tracker.db"))
    return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
  }

  /// The database inside a chosen folder: the folder of a Docker checkout (`db/job_tracker.db`), its
  /// `db` folder, or the file itself.
  public static func database(in chosen: URL) -> URL? {
    var isFolder: ObjCBool = false
    guard FileManager.default.fileExists(atPath: chosen.path, isDirectory: &isFolder) else {
      return nil
    }
    guard isFolder.boolValue else { return chosen }
    return ["db/job_tracker.db", "job_tracker.db"].map { chosen.appendingPathComponent($0) }
      .first { FileManager.default.fileExists(atPath: $0.path) }
  }

  /// The legacy layout keeps `uploads/` beside the `db/` folder that holds the database.
  public static func guessUploads(for database: URL) -> URL? {
    let candidate = database.deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("uploads", isDirectory: true)
    var isDirectory: ObjCBool = false
    return FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory)
      && isDirectory.boolValue ? candidate : nil
  }

  private static let tables: [(name: String, key: String)] = [
    ("applications", "id"), ("application_events", "id"), ("application_images", "id"),
    ("app_metadata", "key"), ("import_operations", "token"),
  ]

  // MARK: Migrate

  public func migrate(databaseURL: URL, uploadsURL: URL?) throws -> LegacyMigrationReport {
    let fm = FileManager.default
    guard fm.fileExists(atPath: databaseURL.path) else {
      throw LegacyMigrationError.databaseMissing
    }

    var report = LegacyMigrationReport()
    report.sourceDatabase = databaseURL.path
    report.sourceUploads = uploadsURL?.path
    let sourceFilesBefore = try Self.fingerprint(of: databaseURL)
    // The fingerprint's first entry is the database itself; its last field is the SHA-256.
    report.sourceDatabaseSHA256 =
      sourceFilesBefore.first?.split(separator: ":").last.map(String.init) ?? ""

    let stamp = BackupService.uniqueStamp()
    let staging = paths.staging.appendingPathComponent("legacy-\(stamp)", isDirectory: true)
    try fm.createDirectory(at: staging, withIntermediateDirectories: true)
    let snapshot = staging.appendingPathComponent("source-snapshot.sqlite")
    let migrated = staging.appendingPathComponent(AppPaths.databaseFileName)
    let stagedAttachments = staging.appendingPathComponent("Attachments", isDirectory: true)
    // The folder is kept as evidence, but only the source snapshot is evidence. If the run does not
    // promote, the migrated copy and the full copy of the uploads are removed rather than kept forever.
    var promoted = false
    defer {
      if !promoted {
        try? fm.removeItem(at: migrated)
        try? fm.removeItem(at: stagedAttachments)
      }
    }

    // 1. Copy the original files (including any write-ahead log) and make the copy self-contained.
    //    The original cannot be opened read-only when it is a clean WAL database, so it is never opened.
    for suffix in ["", "-wal", "-shm"] {
      let source = URL(fileURLWithPath: databaseURL.path + suffix)
      if fm.fileExists(atPath: source.path) {
        try fm.copyItem(at: source, to: URL(fileURLWithPath: snapshot.path + suffix))
      }
    }
    if fm.fileExists(atPath: databaseURL.path + "-wal"),
      (try? fm.attributesOfItem(atPath: databaseURL.path + "-wal")[.size] as? Int) ?? 0 > 0
    {
      report.warnings.append(
        "The original database had unmerged changes in its write-ahead log; they were included. "
          + "Stop the Docker app before migrating so the copy is a single consistent moment.")
    }
    try Self.makeSelfContained(snapshot, report: &report)

    // 2. Upgrade a second copy to the native schema. Native steps only add columns.
    try fm.copyItem(at: snapshot, to: migrated)
    try Self.prepareNative(migrated)

    // 3. Copy the uploads and verify every file by checksum.
    if let uploadsURL, fm.fileExists(atPath: uploadsURL.path) {
      try fm.copyItem(at: uploadsURL, to: stagedAttachments)
      try Self.verifyCopiedFiles(from: uploadsURL, to: stagedAttachments, report: &report)
    } else {
      try fm.createDirectory(at: stagedAttachments, withIntermediateDirectories: true)
    }

    // 4. Reconcile the legacy copy against the migrated store.
    try Self.reconcile(
      snapshot: snapshot, migrated: migrated, attachments: stagedAttachments, report: &report)

    // 5. The original must be byte-for-byte what it was.
    report.sourceUnchanged = try Self.fingerprint(of: databaseURL) == sourceFilesBefore
    if !report.sourceUnchanged {
      report.differences.append(
        "The original database changed while it was being copied. Stop the Docker app and run again."
      )
    }

    try fm.createDirectory(at: paths.migrationReports, withIntermediateDirectories: true)
    let reportFile = paths.migrationReports.appendingPathComponent("legacy-migration-\(stamp).json")
    report.reportFile = reportFile.path
    guard report.isClean else {
      try Self.write(report, to: reportFile)
      throw LegacyMigrationError.reconciliationFailed(report)
    }

    // 6. Only a clean result replaces the live store; the old one is moved aside, not deleted.
    let previous = try StoreSwap.replace(
      liveDatabase: paths.database, liveAttachments: paths.attachments, withDatabase: migrated,
      attachments: stagedAttachments,
      previousStoreFolder: paths.staging.appendingPathComponent(
        "previous-\(stamp)", isDirectory: true),
      journal: paths.staging.appendingPathComponent(StoreSwap.journalName))
    promoted = true
    report.promoted = true
    report.previousStore = previous?.path
    try Self.write(report, to: reportFile)
    return report
  }

  // MARK: Steps

  /// Recovers the copied write-ahead log and leaves one plain database file.
  private static func makeSelfContained(_ snapshot: URL, report: inout LegacyMigrationReport) throws
  {
    do {
      let copy = try SQLiteDatabase(path: snapshot)
      let tables = Set(
        try copy.rows("SELECT name FROM sqlite_schema WHERE type='table'").compactMap {
          $0.string(0)
        })
      for required in ["applications", "application_events", "application_images", "migrations"]
      where !tables.contains(required) {
        throw LegacyMigrationError.notALegacyDatabase("It has no \(required) table.")
      }
      let columns = Set(
        try copy.rows("PRAGMA table_info(migrations)").compactMap { $0.string(1) })
      guard columns.contains("name") else {
        throw LegacyMigrationError.notALegacyDatabase("It is not a legacy-format migration ledger.")
      }
      guard try Schema.appliedMigrations(copy).contains(Schema.legacyFinalMigration) else {
        throw LegacyMigrationError.unsupportedGeneration
      }
      guard try copy.integrityCheckPasses() else {
        throw LegacyMigrationError.notALegacyDatabase("It failed SQLite's integrity check.")
      }
      _ = try copy.rows("PRAGMA wal_checkpoint(TRUNCATE)")
      _ = try copy.rows("PRAGMA journal_mode=DELETE")
    } catch let error as LegacyMigrationError {
      throw error
    } catch {
      throw LegacyMigrationError.notALegacyDatabase(error.localizedDescription)
    }
    for suffix in ["-wal", "-shm"] {
      try? FileManager.default.removeItem(atPath: snapshot.path + suffix)
    }
  }

  private static func prepareNative(_ migrated: URL) throws {
    let native = try SQLiteDatabase(path: migrated)
    try Schema.prepare(native)
    _ = try native.rows("PRAGMA wal_checkpoint(TRUNCATE)")
    _ = try native.rows("PRAGMA journal_mode=DELETE")
    for suffix in ["-wal", "-shm"] {
      try? FileManager.default.removeItem(atPath: migrated.path + suffix)
    }
  }

  private static func regularFiles(under folder: URL) -> [URL] {
    let enumerator = FileManager.default.enumerator(
      at: folder, includingPropertiesForKeys: [.isRegularFileKey])
    return (enumerator?.compactMap { $0 as? URL } ?? []).filter {
      (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }
  }

  private static func relativePath(_ file: URL, in root: URL) -> String {
    let base = root.resolvingSymlinksInPath().path + "/"
    let full = file.resolvingSymlinksInPath().path
    return full.hasPrefix(base) ? String(full.dropFirst(base.count)) : file.lastPathComponent
  }

  private static func verifyCopiedFiles(
    from source: URL, to copy: URL, report: inout LegacyMigrationReport
  ) throws {
    for file in regularFiles(under: source) {
      let relative = relativePath(file, in: source)
      let target = copy.appendingPathComponent(relative)
      guard FileManager.default.fileExists(atPath: target.path) else {
        report.differences.append("Upload file \(relative) was not copied.")
        continue
      }
      if try Checksum.sha256(of: file) != Checksum.sha256(of: target) {
        report.differences.append("Upload file \(relative) differs after copying.")
      }
      report.attachmentFilesCopied += 1
    }
  }

  /// Size and modification time of the database and its companions, to prove the original was untouched.
  private static func fingerprint(of database: URL) throws -> [String] {
    try ["", "-wal", "-shm"].map { suffix in
      let path = database.path + suffix
      guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
        return "\(suffix):absent"
      }
      let size = attributes[.size] as? Int ?? -1
      let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
      return "\(suffix):\(size):\(modified):\(try Checksum.sha256(of: URL(fileURLWithPath: path)))"
    }
  }

  // MARK: Reconciliation

  private static func canonical(_ value: Any) -> String {
    switch value {
    case is NSNull: "NULL"
    case let value as Int64: "I:\(value)"
    case let value as Double: "R:\(value)"
    case let value as String: "T:\(value)"
    default: "?:\(value)"
    }
  }

  private static func reconcile(
    snapshot: URL, migrated: URL, attachments: URL, report: inout LegacyMigrationReport
  ) throws {
    let source = try SQLiteDatabase(path: snapshot, readOnly: true)
    let native = try SQLiteDatabase(path: migrated, readOnly: true)

    for table in tables {
      let sourceColumns = try source.rows("PRAGMA table_info(\(table.name))").compactMap {
        $0.string(1)
      }
      guard !sourceColumns.isEmpty else { continue }
      let nativeColumns = Set(
        try native.rows("PRAGMA table_info(\(table.name))").compactMap { $0.string(1) })
      let shared = sourceColumns.filter { nativeColumns.contains($0) }
      if shared.count != sourceColumns.count {
        report.differences.append(
          "\(table.name) lost columns: \(Set(sourceColumns).subtracting(nativeColumns).sorted().joined(separator: ", "))."
        )
      }
      let select =
        "SELECT \(shared.joined(separator: ",")) FROM \(table.name) ORDER BY \(table.key)"
      let before = try source.rows(select)
      let after = try native.rows(select)
      report.tables.append(.init(table: table.name, source: before.count, native: after.count))
      if before.count != after.count {
        report.differences.append(
          "\(table.name): \(before.count) rows in the original, \(after.count) migrated.")
      }
      let keyIndex = shared.firstIndex(of: table.key) ?? 0
      var migratedRows: [String: [String]] = [:]
      for row in after { migratedRows[canonical(row.values[keyIndex])] = row.values.map(canonical) }
      var mismatches = 0
      for row in before {
        let values = row.values.map(canonical)
        let key = canonical(row.values[keyIndex])
        guard let other = migratedRows[key] else {
          mismatches += 1
          if mismatches <= 10 {
            report.differences.append("\(table.name) \(key) is missing after migration.")
          }
          continue
        }
        if other != values {
          mismatches += 1
          if mismatches <= 10,
            let column = zip(shared, zip(values, other)).first(where: { $1.0 != $1.1 })
          {
            report.differences.append(
              "\(table.name) \(key): column \(column.0) is \(column.1.0) in the original but \(column.1.1) after migration."
            )
          }
        }
      }
      if mismatches > 10 {
        report.differences.append("\(table.name): \(mismatches) rows differ in total.")
      }
    }

    guard try native.integrityCheckPasses() else {
      report.differences.append("The migrated database failed SQLite's integrity check.")
      return
    }
    let orphans = try native.rows("PRAGMA foreign_key_check")
    if !orphans.isEmpty {
      report.warnings.append(
        "\(orphans.count) rows point at an application that does not exist. They were kept as they were."
      )
    }

    // Distributions and unfamiliar values, taken from the migrated store.
    for row in try native.rows("SELECT status, COUNT(*) FROM applications GROUP BY status") {
      report.statusDistribution[row.string(0) ?? "(blank)"] = Int(row.int64(1) ?? 0)
    }
    report.inactiveApplications = Int(
      try native.rows("SELECT COUNT(*) FROM applications WHERE inactive_at IS NOT NULL").first?
        .int64(0) ?? 0)
    for (column, known) in [
      ("status", Set(ApplicationStatus.allCases.map(\.rawValue))),
      ("source", Set(ApplicationSource.allCases.map(\.rawValue))),
      ("work_mode", Set(WorkMode.allCases.map(\.rawValue))),
    ] {
      for row in try native.rows(
        "SELECT \(column), COUNT(*) FROM applications GROUP BY \(column)")
      {
        let value = row.string(0)
        if value == nil || !known.contains(value!) {
          report.unknownValues.append(
            "\(column) \(value.map { "\"\($0)\"" } ?? "(empty)"): \(row.int64(1) ?? 0) applications"
          )
        }
      }
    }
    let blank = Int(
      try native.rows("SELECT COUNT(*) FROM applications WHERE TRIM(company)=''").first?.int64(0)
        ?? 0)
    if blank > 0 {
      report.warnings.append(
        "\(blank) applications have no company name. They were kept as they were.")
    }

    // Attachment files against image rows.
    let storedPaths = try native.rows("SELECT stored_path, size_bytes FROM application_images")
    report.referencedImages = storedPaths.count
    let present = Set(regularFiles(under: attachments).map { relativePath($0, in: attachments) })
    var referenced = Set<String>()
    for row in storedPaths {
      guard let path = row.string(0) else { continue }
      referenced.insert(path)
      if !present.contains(path) {
        report.missingFiles.append(path)
      } else if let expected = row.int64(1),
        let size = try? attachments.appendingPathComponent(path).resourceValues(forKeys: [
          .fileSizeKey
        ]).fileSize,
        Int64(size) != expected
      {
        report.warnings.append("\(path) is \(size) bytes but the original records \(expected).")
      }
    }
    report.unreferencedFiles = present.subtracting(referenced).filter { !$0.hasSuffix(".DS_Store") }
      .sorted()
    if !report.missingFiles.isEmpty {
      report.warnings.append(
        "\(report.missingFiles.count) screenshots listed in the database were not in the uploads folder."
      )
    }
    if !report.unreferencedFiles.isEmpty {
      report.warnings.append(
        "\(report.unreferencedFiles.count) files in the uploads folder are not used by any screenshot. They were copied and kept."
      )
    }
  }

  private static func write(_ report: LegacyMigrationReport, to file: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(report).write(to: file, options: .atomic)
  }
}
