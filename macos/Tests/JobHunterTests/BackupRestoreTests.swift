import XCTest

@testable import JobHunter

final class BackupRestoreTests: XCTestCase {
  private struct Layout {
    let root: URL
    var database: URL { root.appendingPathComponent("Data/job-hunter.sqlite") }
    var attachments: URL { root.appendingPathComponent("Attachments") }
    var backups: URL { root.appendingPathComponent("Backups") }
    var staging: URL { root.appendingPathComponent("Staging") }
    var service: BackupService {
      BackupService(databaseURL: database, attachmentsURL: attachments)
    }
  }

  private func makeLayout() throws -> Layout {
    let layout = Layout(root: try makeTempDirectory())
    try FileManager.default.createDirectory(
      at: layout.attachments, withIntermediateDirectories: true)
    return layout
  }

  private func companies(in database: URL) throws -> [String] {
    // Read-write: a live store is in WAL mode, which cannot be opened read-only without a -shm file.
    let raw = try SQLiteDatabase(path: database)
    return try raw.rows("SELECT company FROM applications ORDER BY id").compactMap { $0.string(0) }
  }

  func testBackupIncludesRowsStillInTheWriteAheadLog() async throws {
    let layout = try makeLayout()
    let db = try AppDatabase(path: layout.database)  // stays open, so its WAL is not checkpointed
    for name in ["One", "Two", "Three"] {
      _ = try await db.create(Application(company: name, roleTitle: "R"))
    }
    let wal = layout.database.path + "-wal"
    XCTAssertTrue(FileManager.default.fileExists(atPath: wal), "premise: data is in the WAL")

    let folder = try layout.service.createBackup(destination: layout.backups)
    XCTAssertEqual(
      try companies(in: folder.appendingPathComponent("job-hunter.sqlite")),
      [
        "One", "Two", "Three",
      ])
    withExtendedLifetime(db) {}
  }

  func testBackupIsASingleFileWithRealChecksums() async throws {
    let layout = try makeLayout()
    let db = try AppDatabase(path: layout.database)
    _ = try await db.create(Application(company: "A", roleTitle: "R"))
    try Data("image-bytes".utf8).write(to: layout.attachments.appendingPathComponent("a.png"))

    let folder = try layout.service.createBackup(destination: layout.backups)
    let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    XCTAssertEqual(names, ["Attachments", "job-hunter.sqlite", "manifest.json"])

    let manifest = try layout.service.verify(folder)
    XCTAssertEqual(manifest.version, 2)
    XCTAssertEqual(manifest.databaseSHA256?.count, 64)
    XCTAssertEqual(manifest.attachments.map(\.path), ["Attachments/a.png"])
    XCTAssertEqual(manifest.attachments.first?.sha256, Checksum.sha256(Data("image-bytes".utf8)))
    XCTAssertEqual(manifest.attachments.first?.bytes, 11)
    withExtendedLifetime(db) {}
  }

  func testNestedFolderNamedAttachmentsKeepsCorrectRelativePaths() async throws {
    let layout = try makeLayout()
    _ = try AppDatabase(path: layout.database)
    let nested = layout.attachments.appendingPathComponent("7/Attachments")
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    try Data("x".utf8).write(to: nested.appendingPathComponent("deep.png"))
    let manifest = try layout.service.verify(
      try layout.service.createBackup(destination: layout.backups))
    XCTAssertEqual(manifest.attachments.map(\.path), ["Attachments/7/Attachments/deep.png"])
  }

  func testTwoBackupsInTheSameSecondDoNotCollide() async throws {
    let layout = try makeLayout()
    _ = try AppDatabase(path: layout.database)
    let first = try layout.service.createBackup(destination: layout.backups)
    let second = try layout.service.createBackup(destination: layout.backups)
    XCTAssertNotEqual(first, second)
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(atPath: layout.backups.path).count, 2)
  }

  func testTamperedAttachmentFailsVerification() async throws {
    let layout = try makeLayout()
    _ = try AppDatabase(path: layout.database)
    try Data("original".utf8).write(to: layout.attachments.appendingPathComponent("a.png"))
    let folder = try layout.service.createBackup(destination: layout.backups)
    try Data("tampered".utf8).write(to: folder.appendingPathComponent("Attachments/a.png"))
    XCTAssertThrowsError(try layout.service.verify(folder)) { error in
      guard case BackupService.BackupError.invalid = error else { return XCTFail("\(error)") }
    }
  }

  func testTamperedDatabaseFailsVerification() async throws {
    let layout = try makeLayout()
    _ = try AppDatabase(path: layout.database)
    let folder = try layout.service.createBackup(destination: layout.backups)
    let file = folder.appendingPathComponent("job-hunter.sqlite")
    var bytes = try Data(contentsOf: file)
    bytes[bytes.count - 1] ^= 0xFF
    try bytes.write(to: file)
    XCTAssertThrowsError(try layout.service.verify(folder))
  }

  func testManifestPathsCannotEscapeTheBackupFolder() throws {
    let layout = try makeLayout()
    let folder = layout.backups.appendingPathComponent("evil")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let secret = layout.root.appendingPathComponent("secret.txt")
    try Data("secret".utf8).write(to: secret)
    try Data("db".utf8).write(to: folder.appendingPathComponent("job-hunter.sqlite"))
    let manifest = """
      {"version":2,"createdAt":"x","databaseFile":"job-hunter.sqlite","databaseSHA256":"\(Checksum.sha256(Data("db".utf8)))",
       "attachments":[{"path":"Attachments/../../secret.txt","sha256":"\(Checksum.sha256(Data("secret".utf8)))","bytes":6}]}
      """
    try Data(manifest.utf8).write(to: folder.appendingPathComponent("manifest.json"))
    XCTAssertThrowsError(try layout.service.verify(folder))
  }

  func testVersionOneManifestFromTheFirstBuildStillVerifies() throws {
    let layout = try makeLayout()
    let folder = layout.backups.appendingPathComponent("old")
    try FileManager.default.createDirectory(
      at: folder.appendingPathComponent("Attachments"), withIntermediateDirectories: true)
    try Data("db".utf8).write(to: folder.appendingPathComponent("job-hunter.sqlite"))
    try Data("img".utf8).write(to: folder.appendingPathComponent("Attachments/s.png"))
    let hex = Data("img".utf8).map { String(format: "%02x", $0) }.joined()
    let manifest = """
      {"version":1,"createdAt":"x","databaseFile":"job-hunter.sqlite",
       "attachments":["Attachments/s.png"],"checksums":{"Attachments/s.png":"\(hex)"}}
      """
    try Data(manifest.utf8).write(to: folder.appendingPathComponent("manifest.json"))
    let result = try layout.service.verify(folder)
    XCTAssertEqual(result.version, 1)
    XCTAssertEqual(result.attachments.count, 1)
  }

  func testRestoreReplacesTheStoreAndKeepsThePreviousOne() async throws {
    let layout = try makeLayout()
    // A backup of store B.
    let other = try makeLayout()
    do {
      let b = try AppDatabase(path: other.database)
      _ = try await b.create(Application(company: "FromBackup", roleTitle: "R"))
      try await b.checkpoint()
    }
    try Data("backup-shot".utf8).write(to: other.attachments.appendingPathComponent("b.png"))
    let backup = try other.service.createBackup(destination: other.backups)

    // The live store A.
    do {
      let a = try AppDatabase(path: layout.database)
      _ = try await a.create(Application(company: "Live", roleTitle: "R"))
      try await a.checkpoint()
    }
    try Data("live-shot".utf8).write(to: layout.attachments.appendingPathComponent("a.png"))

    let result = try layout.service.restore(from: backup, staging: layout.staging)
    XCTAssertEqual(result.applications, 1)
    XCTAssertEqual(try companies(in: layout.database), ["FromBackup"])
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: layout.attachments.appendingPathComponent("b.png").path))
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: layout.attachments.appendingPathComponent("a.png").path))

    let previous = try XCTUnwrap(result.previousStore)
    XCTAssertEqual(
      try companies(in: previous.appendingPathComponent("job-hunter.sqlite")), ["Live"])
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: previous.appendingPathComponent("Attachments/a.png").path))

    // The restored store opens normally and accepts writes.
    let reopened = try AppDatabase(path: layout.database)
    _ = try await reopened.create(Application(company: "After", roleTitle: "R"))
    let names = try await reopened.list().map(\.company)
    XCTAssertEqual(Set(names), ["FromBackup", "After"])
  }

  /// SQLite skips the close-time checkpoint and WAL delete when a connection's database file has been
  /// moved, so a connection left open across a restore cannot remove the restored store's -wal.
  func testAnOldConnectionClosingAfterARestoreLeavesTheNewStoreIntact() async throws {
    let layout = try makeLayout()
    let other = try makeLayout()
    do {
      let b = try AppDatabase(path: other.database)
      _ = try await b.create(Application(company: "FromBackup", roleTitle: "R"))
      try await b.checkpoint()
    }
    let backup = try other.service.createBackup(destination: other.backups)

    var old: AppDatabase? = try AppDatabase(path: layout.database)
    _ = try await old?.create(Application(company: "Live", roleTitle: "R"))
    _ = try layout.service.restore(from: backup, staging: layout.staging)
    let restored = try AppDatabase(path: layout.database)
    _ = try await restored.create(Application(company: "BeforeRelease", roleTitle: "R"))
    old = nil
    _ = try await restored.create(Application(company: "AfterRelease", roleTitle: "R"))

    XCTAssertTrue(FileManager.default.fileExists(atPath: layout.database.path + "-wal"))
    XCTAssertEqual(
      try companies(in: layout.database), ["FromBackup", "BeforeRelease", "AfterRelease"])
  }

  /// A screenshot whose file was lost must not block backups: it is reported, before and after restore.
  func testAMissingScreenshotIsReportedNotFatal() async throws {
    let layout = try makeLayout()
    let service = try AttachmentService(root: layout.attachments)
    let png = try makeTempDirectory().appendingPathComponent("s.png")
    try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0]).write(to: png)
    do {
      let db = try AppDatabase(path: layout.database)
      let kept = try service.stage(png, folder: "1")
      let lost = try service.stage(png, folder: "1")
      _ = try await db.create(Application(company: "A", roleTitle: "R"), attachments: [kept, lost])
      try FileManager.default.removeItem(at: service.url(for: lost))
      await db.close()

      let backup = try layout.service.createBackup(destination: layout.backups)
      XCTAssertEqual(try BackupService.missingAttachments(inBackup: backup), [lost.storedPath])
      let result = try layout.service.restore(from: backup, staging: layout.staging)
      XCTAssertEqual(result.missingAttachments, [lost.storedPath])
      XCTAssertEqual(result.attachments, 1)
    }
  }

  func testStoredPathsMustStayInsideTheAttachmentsFolder() {
    for good in ["7/A.png", "application_images/7/b.jpg"] {
      XCTAssertTrue(AttachmentService.isConfined(storedPath: good), good)
    }
    for bad in ["", "/etc/hosts", "../Data/job-hunter.sqlite", "7/../../x", "7//x.png", "./x.png"] {
      XCTAssertFalse(AttachmentService.isConfined(storedPath: bad), bad)
    }
  }

  func testFailedRestoreLeavesTheLiveStoreUntouched() async throws {
    let layout = try makeLayout()
    do {
      let a = try AppDatabase(path: layout.database)
      _ = try await a.create(Application(company: "Live", roleTitle: "R"))
      try await a.checkpoint()
    }
    let source = try makeLayout()
    _ = try AppDatabase(path: source.database)
    let backup = try source.service.createBackup(destination: source.backups)
    try Data("corrupt".utf8).write(to: backup.appendingPathComponent("job-hunter.sqlite"))

    XCTAssertThrowsError(try layout.service.restore(from: backup, staging: layout.staging))
    XCTAssertEqual(try companies(in: layout.database), ["Live"])
  }
}

final class BackupHardeningTests: XCTestCase {
  private let fm = FileManager.default

  func testABackupWhoseDatabaseIsALinkIsRefused() async throws {
    let paths = AppPaths(root: try makeTempDirectory())
    _ = try AppDatabase(path: paths.database)
    let service = BackupService(databaseURL: paths.database, attachmentsURL: paths.attachments)
    let backup = try service.createBackup(destination: paths.backups)
    let file = backup.appendingPathComponent("job-hunter.sqlite")
    let elsewhere = try makeTempDirectory().appendingPathComponent("elsewhere.sqlite")
    try fm.moveItem(at: file, to: elsewhere)
    try fm.createSymbolicLink(at: file, withDestinationURL: elsewhere)
    XCTAssertThrowsError(try service.verify(backup)) { error in
      guard case BackupService.BackupError.invalid = error else { return XCTFail("\(error)") }
    }
  }

  func testRestoreCopiesOnlyTheFilesTheManifestLists() async throws {
    let paths = AppPaths(root: try makeTempDirectory())
    try fm.createDirectory(at: paths.attachments, withIntermediateDirectories: true)
    _ = try AppDatabase(path: paths.database)
    try Data("shot".utf8).write(to: paths.attachments.appendingPathComponent("a.png"))
    let service = BackupService(databaseURL: paths.database, attachmentsURL: paths.attachments)
    let backup = try service.createBackup(destination: paths.backups)
    try Data("planted".utf8).write(to: backup.appendingPathComponent("Attachments/extra.png"))

    let live = AppPaths(root: try makeTempDirectory())
    _ = try AppDatabase(path: live.database)
    _ = try BackupService(databaseURL: live.database, attachmentsURL: live.attachments)
      .restore(from: backup, staging: live.staging)
    XCTAssertTrue(fm.fileExists(atPath: live.attachments.appendingPathComponent("a.png").path))
    XCTAssertFalse(fm.fileExists(atPath: live.attachments.appendingPathComponent("extra.png").path))
  }

  func testRecentlyUpdatedSortsByTheInstantAcrossOffsets() async throws {
    let url = try makeTempDirectory().appendingPathComponent("tz.sqlite")
    let db = try AppDatabase(path: url)
    // 10:00+05:30 is 04:30 UTC; 06:00+00:00 is later even though its text sorts first.
    try SQLiteDatabase(path: url).exec(
      """
      INSERT INTO applications(id,company,role_title,created_at,updated_at) VALUES
        (1,'India','R','t','2026-10-27T10:00:00+05:30'),
        (2,'London','R','t','2026-10-27T06:00:00+00:00');
      """)
    let order = try await db.list(.init(visibility: .all, sort: .recentlyUpdated)).map(\.company)
    XCTAssertEqual(order, ["London", "India"])
  }
}
