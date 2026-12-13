import XCTest

@testable import JobHunter

/// The guards that keep a store from being replaced or lost quietly.
@MainActor
final class StoreGuardTests: XCTestCase {
  private let fm = FileManager.default

  func testAMissingDatabaseBesideBackupsStopsInsteadOfCreatingAnEmptyStore() throws {
    let paths = AppPaths(root: try makeTempDirectory().appendingPathComponent("JobHunter"))
    let backup = paths.backups.appendingPathComponent("JobHunter-Backup-1-aa")
    try fm.createDirectory(at: backup, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: backup.appendingPathComponent("manifest.json"))

    let state = AppState(paths: paths)
    XCTAssertNil(state.database)
    XCTAssertTrue(state.startupError?.contains("backups") == true, state.startupError ?? "")
    XCTAssertFalse(fm.fileExists(atPath: paths.database.path))
  }

  func testALeftoverDataFolderAloneIsEnoughToStop() throws {
    let paths = AppPaths(root: try makeTempDirectory().appendingPathComponent("JobHunter"))
    try fm.createDirectory(at: paths.data, withIntermediateDirectories: true)
    XCTAssertNotNil(paths.missingStoreProblem())
  }

  /// JM-02: an empty or cut-short database file is not a store; nothing is built over it or deletes it.
  func testAnEmptyDatabaseFileStopsTheAppAndIsLeftAlone() throws {
    for bytes in [0, 100] {
      let paths = AppPaths(root: try makeTempDirectory().appendingPathComponent("JobHunter"))
      try fm.createDirectory(at: paths.data, withIntermediateDirectories: true)
      try Data(repeating: 0, count: bytes).write(to: paths.database)
      XCTAssertFalse(paths.hasStore)

      let state = makeAppState(paths: paths)
      XCTAssertNil(state.database)
      XCTAssertTrue(
        state.startupError?.contains(paths.database.path) == true, state.startupError ?? "")
      XCTAssertTrue(state.startupError?.contains("\(bytes) bytes") == true)
      XCTAssertEqual(try Data(contentsOf: paths.database).count, bytes, "the file is untouched")
    }
  }

  func testAChosenFolderThatIsNotThereIsReportedNotCreated() throws {
    let gone = try makeTempDirectory().appendingPathComponent("Unplugged/JobHunter")
    let state = AppState(paths: AppPaths(root: gone, isChosenFolder: true))
    XCTAssertNil(state.database)
    XCTAssertTrue(state.startupError?.contains("not available") == true)
    XCTAssertFalse(fm.fileExists(atPath: gone.path), "nothing is created in its place")
  }

  /// JA-01: while a chosen folder is missing, a browser link or "Show in Finder" creates nothing, so
  /// Try Again cannot start an empty store in its place.
  func testAMissingChosenFolderIsNeverCreatedByALinkOrShowInFinder() throws {
    let parent = try makeTempDirectory()
    let gone = parent.appendingPathComponent("Unplugged/JobHunter")
    let state = makeAppState(paths: AppPaths(root: gone, isChosenFolder: true))
    let token = String(repeating: "a", count: 64)
    let link = URL(string: "jobhunter://quick-add?company=A&role=R&autosave=1&token=\(token)")!
    XCTAssertNil(state.handle(url: link), "without a stored token it is not saved")
    XCTAssertEqual(state.quickAddDraft?.company, "A")
    XCTAssertEqual(state.paths.nearestExistingFolder.path, parent.standardizedFileURL.path)
    XCTAssertFalse(fm.fileExists(atPath: gone.path))
    XCTAssertFalse(fm.fileExists(atPath: gone.deletingLastPathComponent().path))
    state.openStore()  // Try Again
    XCTAssertNil(state.database)
    XCTAssertFalse(fm.fileExists(atPath: gone.path))
  }

  func testAnAutosaveTokenAloneShowsTheFolderWasUsed() throws {
    let paths = AppPaths(root: try makeTempDirectory().appendingPathComponent("JobHunter"))
    try fm.createDirectory(at: paths.root, withIntermediateDirectories: true)
    try Data(String(repeating: "a", count: 64).utf8).write(
      to: paths.root.appendingPathComponent(AutosaveToken.fileName))
    XCTAssertEqual(paths.usageEvidence().count, 1)
    XCTAssertNotNil(paths.missingStoreProblem())
    XCTAssertEqual(paths.nearestExistingFolder.path, paths.root.standardizedFileURL.path)
  }

  func testAFreshFolderStillGetsANewStore() throws {
    let paths = AppPaths(root: try makeTempDirectory().appendingPathComponent("JobHunter"))
    XCTAssertTrue(paths.usageEvidence().isEmpty)
    XCTAssertNotNil(AppState(paths: paths).database)
  }

  func testADatabaseWithSomeoneElsesTablesIsRefusedAndLeftAlone() throws {
    let url = try makeTempDirectory().appendingPathComponent("other.sqlite")
    try makeRawDatabase(at: url, "CREATE TABLE notes(body TEXT); INSERT INTO notes VALUES('x');")
    let before = try Data(contentsOf: url)
    XCTAssertThrowsError(try AppDatabase(path: url)) { error in
      guard case DatabaseError.unsupportedSchema = error else { return XCTFail("\(error)") }
    }
    XCTAssertEqual(try Data(contentsOf: url), before)
  }

  func testARealVersionOneBackupStillRestores() async throws {
    let source = AppPaths(root: try makeTempDirectory())
    do {
      let db = try AppDatabase(path: source.database)
      _ = try await db.create(Application(company: "FromV1", roleTitle: "R"))
      await db.close()
    }
    let backup = try makeTempDirectory().appendingPathComponent("v1")
    try fm.createDirectory(at: backup, withIntermediateDirectories: true)
    try fm.copyItem(at: source.database, to: backup.appendingPathComponent("job-hunter.sqlite"))
    let manifest = """
      {"version":1,"createdAt":"x","databaseFile":"job-hunter.sqlite","attachments":[],"checksums":{}}
      """
    try Data(manifest.utf8).write(to: backup.appendingPathComponent("manifest.json"))

    let live = AppPaths(root: try makeTempDirectory())
    _ = try AppDatabase(path: live.database)
    let result = try BackupService(databaseURL: live.database, attachmentsURL: live.attachments)
      .restore(from: backup, staging: live.staging)
    XCTAssertEqual(result.applications, 1)
  }
}

/// JA-09: the data folder picker offers a new store only in a fresh folder, and warns about cloud sync.
final class DataFolderPickerTests: XCTestCase {
  func testANewStoreIsOfferedOnlyInAFreshFolder() async throws {
    let fresh = try makeTempDirectory()
    XCTAssertEqual(DataFolderPicker.outcome(for: fresh), .offerNewStore)

    let used = try makeTempDirectory()
    try FileManager.default.createDirectory(
      at: AppPaths(root: used).backups.appendingPathComponent("JobHunter-Backup-1"),
      withIntermediateDirectories: true)
    try Data("{}".utf8).write(
      to: AppPaths(root: used).backups.appendingPathComponent("JobHunter-Backup-1/manifest.json"))
    guard case .refuse(let message) = DataFolderPicker.outcome(for: used) else {
      return XCTFail("a used folder without its database must be refused")
    }
    XCTAssertTrue(message.contains("backups"), message)

    let store = try makeTempDirectory()
    let db = try AppDatabase(path: AppPaths(root: store).database)
    await db.close()
    XCTAssertEqual(DataFolderPicker.outcome(for: store), .open)
  }

  func testCloudSyncedFoldersAreRecognised() {
    let home = URL(fileURLWithPath: "/Users/someone")
    for path in [
      "/Users/someone/Library/Mobile Documents/com~apple~CloudDocs/JobHunter",
      "/Users/someone/Library/CloudStorage/Dropbox/JobHunter",
    ] {
      XCTAssertTrue(DataFolderPicker.isCloudSynced(URL(fileURLWithPath: path), home: home), path)
    }
    for path in [
      "/Users/someone/Library/Application Support/JobHunter",
      "/Users/someone/Library/CloudStorageOld/JobHunter", "/Volumes/Drive/JobHunter",
    ] {
      XCTAssertFalse(DataFolderPicker.isCloudSynced(URL(fileURLWithPath: path), home: home), path)
    }
  }
}
