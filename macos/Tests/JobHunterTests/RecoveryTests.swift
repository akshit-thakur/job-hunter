import XCTest

@testable import JobHunter

final class RecoveryTests: XCTestCase {
  private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0])
  private let fm = FileManager.default

  private func write(_ text: String, _ url: URL) throws {
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
  }

  private func journal(_ moves: [(URL, URL)], completed: Int, at url: URL) throws {
    let record = StoreSwap.Journal(
      startedAt: "x", moves: moves.map { StoreSwap.Move(from: $0.0.path, to: $0.1.path) },
      completed: completed)
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(record).write(to: url)
  }

  // MARK: Swap journal

  /// The worst moment to crash: the live database has been moved aside but the new one is not in place.
  func testACrashMidSwapIsRolledBackSoTheLiveStoreReturns() throws {
    let root = try makeTempDirectory()
    let live = root.appendingPathComponent("Data/job-hunter.sqlite")
    let liveAttachments = root.appendingPathComponent("Attachments")
    let previous = root.appendingPathComponent("Staging/previous-1")
    let staged = root.appendingPathComponent("Staging/restore-1/job-hunter.sqlite")
    let journalURL = root.appendingPathComponent("Staging/swap-journal.json")
    try write("staged", staged)
    try write("previous-live", previous.appendingPathComponent("job-hunter.sqlite"))
    try write("shot", previous.appendingPathComponent("Attachments/a.png"))
    try journal(
      [
        (live, previous.appendingPathComponent("job-hunter.sqlite")),
        (liveAttachments, previous.appendingPathComponent("Attachments")),
        (staged, live),
      ], completed: 1, at: journalURL)

    XCTAssertEqual(StoreSwap.recover(journal: journalURL), .rolledBack(2))
    XCTAssertEqual(try String(contentsOf: live, encoding: .utf8), "previous-live")
    XCTAssertTrue(fm.fileExists(atPath: liveAttachments.appendingPathComponent("a.png").path))
    XCTAssertTrue(fm.fileExists(atPath: staged.path), "the staged copy is left where it was")
    XCTAssertFalse(fm.fileExists(atPath: journalURL.path))
  }

  /// The live path is the source of move 1 and the target of move 2. After both, the file system alone
  /// would say move 1 never happened; the journal's counter is what makes this unambiguous.
  func testASwapThatFinishedBeforeTheJournalWasRemovedIsKept() throws {
    for completed in [1, 2] {  // 1: the app died between the last rename and the journal update
      let root = try makeTempDirectory()
      let live = root.appendingPathComponent("Data/job-hunter.sqlite")
      let previous = root.appendingPathComponent("Staging/previous-1/job-hunter.sqlite")
      let staged = root.appendingPathComponent("Staging/restore-1/job-hunter.sqlite")
      let journalURL = root.appendingPathComponent("Staging/swap-journal.json")
      try write("old", previous)
      try write("new", live)
      try journal([(live, previous), (staged, live)], completed: completed, at: journalURL)
      XCTAssertEqual(StoreSwap.recover(journal: journalURL), .completed, "completed=\(completed)")
      XCTAssertEqual(
        try String(contentsOf: live, encoding: .utf8), "new", "the restored store must stay")
      XCTAssertEqual(try String(contentsOf: previous, encoding: .utf8), "old")
    }
  }

  func testACrashBeforeAnyMoveChangesNothing() throws {
    let root = try makeTempDirectory()
    let live = root.appendingPathComponent("Data/job-hunter.sqlite")
    let previous = root.appendingPathComponent("Staging/previous-1/job-hunter.sqlite")
    let staged = root.appendingPathComponent("Staging/restore-1/job-hunter.sqlite")
    let journalURL = root.appendingPathComponent("Staging/swap-journal.json")
    try write("live", live)
    try write("staged", staged)
    try journal([(live, previous), (staged, live)], completed: 0, at: journalURL)
    XCTAssertEqual(StoreSwap.recover(journal: journalURL), .rolledBack(0))
    XCTAssertEqual(try String(contentsOf: live, encoding: .utf8), "live")
    XCTAssertEqual(try String(contentsOf: staged, encoding: .utf8), "staged")
  }

  func testAFullyCompletedSwapOnlyRemovesTheJournal() throws {
    let root = try makeTempDirectory()
    let a = root.appendingPathComponent("a")
    let b = root.appendingPathComponent("b")
    try write("x", b)
    let journalURL = root.appendingPathComponent("swap-journal.json")
    try journal([(a, b)], completed: 1, at: journalURL)
    XCTAssertEqual(StoreSwap.recover(journal: journalURL), .completed)
    XCTAssertTrue(fm.fileExists(atPath: b.path))
    XCTAssertFalse(fm.fileExists(atPath: journalURL.path))
  }

  func testNoJournalMeansNothingToDoAndAGarbledOneIsDiscarded() throws {
    let root = try makeTempDirectory()
    let journalURL = root.appendingPathComponent("swap-journal.json")
    XCTAssertNil(StoreSwap.recover(journal: journalURL))
    try write("not json", journalURL)
    XCTAssertNil(StoreSwap.recover(journal: journalURL))
    XCTAssertFalse(fm.fileExists(atPath: journalURL.path))
  }

  /// Moves files for real, except the calls whose 1-based numbers are listed, which throw.
  private final class FailingMover: @unchecked Sendable {
    private var calls = 0
    private let failing: Set<Int>
    init(failing: Set<Int>) { self.failing = failing }
    func move(_ from: String, _ to: String) throws {
      calls += 1
      if failing.contains(calls) { throw CocoaError(.fileWriteUnknown) }
      try FileManager.default.moveItem(atPath: from, toPath: to)
    }
  }

  func testARollbackThatCannotFinishKeepsTheJournalForTheNextLaunch() throws {
    let root = try makeTempDirectory()
    let live = root.appendingPathComponent("Data/job-hunter.sqlite")
    let liveAttachments = root.appendingPathComponent("Attachments")
    let staged = root.appendingPathComponent("Staging/restore-1/job-hunter.sqlite")
    let previous = root.appendingPathComponent("Staging/previous-1")
    let journalURL = root.appendingPathComponent("Staging/swap-journal.json")
    try write("live", live)
    try write("shot", liveAttachments.appendingPathComponent("a.png"))
    try write("staged", staged)
    // Calls 1-2 move the live store aside, 3 (staged into place) fails, 4 (first undo) fails too.
    let mover = FailingMover(failing: [3, 4])
    XCTAssertThrowsError(
      try StoreSwap.replace(
        liveDatabase: live, liveAttachments: liveAttachments, withDatabase: staged,
        attachments: nil, previousStoreFolder: previous, journal: journalURL,
        move: mover.move))
    XCTAssertTrue(fm.fileExists(atPath: journalURL.path), "the journal must survive")
    XCTAssertFalse(fm.fileExists(atPath: live.path))

    XCTAssertEqual(StoreSwap.recover(journal: journalURL), .rolledBack(2))
    XCTAssertEqual(try String(contentsOf: live, encoding: .utf8), "live")
    XCTAssertTrue(fm.fileExists(atPath: liveAttachments.appendingPathComponent("a.png").path))
    XCTAssertFalse(fm.fileExists(atPath: journalURL.path))
  }

  /// If an item cannot be put back at launch, the journal stays and the store is not opened, so an
  /// empty database is never created where the real one should be.
  @MainActor func testAnUnfinishableRecoveryStopsTheAppFromOpeningAnEmptyStore() throws {
    let root = try makeTempDirectory()
    let paths = AppPaths(root: root)
    let previous = paths.staging.appendingPathComponent("previous-1/job-hunter.sqlite")
    let staged = paths.staging.appendingPathComponent("restore-1/job-hunter.sqlite")
    let journalURL = paths.staging.appendingPathComponent(StoreSwap.journalName)
    try write("staged", staged)
    // The journal says the live database was moved aside, but the moved copy is gone.
    try journal([(paths.database, previous), (staged, paths.database)], completed: 1, at: journalURL)

    XCTAssertEqual(StoreSwap.recover(journal: journalURL), .incomplete(1))
    XCTAssertTrue(fm.fileExists(atPath: journalURL.path))
    let report = RecoveryService.beforeOpening(paths)
    XCTAssertEqual(report.swap, .incomplete(1))
    XCTAssertTrue(fm.fileExists(atPath: staged.path), "folders a rollback may need are kept")

    let state = makeAppState(paths: paths)
    XCTAssertNil(state.database)
    XCTAssertTrue(try XCTUnwrap(state.startupError).contains("could not be moved back"))
    XCTAssertFalse(fm.fileExists(atPath: paths.database.path))
  }

  func testASuccessfulRestoreLeavesNoJournal() async throws {
    let root = try makeTempDirectory()
    let paths = AppPaths(root: root)
    do {
      let db = try AppDatabase(path: paths.database)
      _ = try await db.create(Application(company: "A", roleTitle: "R"))
      try await db.checkpoint()
    }
    let service = BackupService(databaseURL: paths.database, attachmentsURL: paths.attachments)
    let backup = try service.createBackup(destination: paths.backups)
    _ = try service.restore(from: backup, staging: paths.staging)
    XCTAssertFalse(
      fm.fileExists(atPath: paths.staging.appendingPathComponent(StoreSwap.journalName).path))
  }

  // MARK: Unfinished backups

  func testBackupsAreOnlyNamedAsFinishedOnceVerified() async throws {
    let root = try makeTempDirectory()
    let paths = AppPaths(root: root)
    _ = try AppDatabase(path: paths.database)
    let service = BackupService(databaseURL: paths.database, attachmentsURL: paths.attachments)
    let backup = try service.createBackup(destination: paths.backups)
    XCTAssertFalse(backup.lastPathComponent.hasSuffix(BackupService.incompleteSuffix))
    let names = try fm.contentsOfDirectory(atPath: paths.backups.path)
    XCTAssertEqual(names, [backup.lastPathComponent])
  }

  func testAFailedBackupLeavesNothingBehind() throws {
    let root = try makeTempDirectory()
    let service = BackupService(
      databaseURL: root.appendingPathComponent("missing.sqlite"),
      attachmentsURL: root.appendingPathComponent("Attachments"))
    XCTAssertThrowsError(
      try service.createBackup(destination: root.appendingPathComponent("Backups")))
    XCTAssertEqual(
      try fm.contentsOfDirectory(atPath: root.appendingPathComponent("Backups").path), [])
  }

  func testOnlyIncompleteBackupFoldersAreRemoved() throws {
    let folder = try makeTempDirectory()
    try write(
      "x", folder.appendingPathComponent("JobHunter-Backup-1-aa-incomplete/job-hunter.sqlite"))
    try write("x", folder.appendingPathComponent("JobHunter-Backup-2-bb/manifest.json"))
    try write("x", folder.appendingPathComponent("Someone-else-incomplete/file"))
    XCTAssertEqual(
      BackupService.removeIncompleteBackups(in: folder), ["JobHunter-Backup-1-aa-incomplete"])
    XCTAssertEqual(
      try fm.contentsOfDirectory(atPath: folder.path).sorted(),
      ["JobHunter-Backup-2-bb", "Someone-else-incomplete"])
  }

  // MARK: Startup sweep

  func testStartupCleansRestoreCopiesButKeepsMigrationEvidenceAndPreviousStores() throws {
    let paths = AppPaths(root: try makeTempDirectory())
    try write("x", paths.staging.appendingPathComponent("restore-ABC/job-hunter.sqlite"))
    try write("x", paths.staging.appendingPathComponent("legacy-1/source-snapshot.sqlite"))
    try write("x", paths.staging.appendingPathComponent("previous-1/job-hunter.sqlite"))
    try write("x", paths.backups.appendingPathComponent("JobHunter-Backup-9-cc-incomplete/x"))
    let report = RecoveryService.beforeOpening(paths)
    XCTAssertEqual(report.removedRestoreCopies, 1)
    XCTAssertEqual(report.removedIncompleteBackups.count, 1)
    XCTAssertEqual(
      try fm.contentsOfDirectory(atPath: paths.staging.path).sorted(), ["legacy-1", "previous-1"])
    XCTAssertFalse(report.isEmpty)
    XCTAssertFalse(report.summary.isEmpty)
  }

  func testUnrecordedNativeFilesAreQuarantinedAndEverythingElseIsLeftAlone() throws {
    let paths = AppPaths(root: try makeTempDirectory())
    let native = "3F2A1B4C-0000-4D5E-8F90-ABCDEF123456.png"
    let recorded = "11111111-2222-3333-4444-555555555555.png"
    let legacy = "dac76387edc84f8f81ecbe69166d8880.png"
    try png.write(to: try url(paths, "12/\(native)"))
    try png.write(to: try url(paths, "12/\(recorded)"))
    try png.write(to: try url(paths, "application_images/7/\(legacy)"))
    try png.write(to: try url(paths, "captures/\(native)"))

    let result = RecoveryService.quarantineUnrecordedFiles(
      paths: paths, referenced: ["12/\(recorded)"], olderThan: Date().addingTimeInterval(60))
    XCTAssertEqual(result.files, ["12/\(native)", "captures/\(native)"])
    let folder = try XCTUnwrap(result.folder)
    XCTAssertTrue(fm.fileExists(atPath: folder.appendingPathComponent("12/\(native)").path))
    XCTAssertTrue(
      fm.fileExists(atPath: paths.attachments.appendingPathComponent("12/\(recorded)").path))
    XCTAssertTrue(
      fm.fileExists(
        atPath: paths.attachments.appendingPathComponent("application_images/7/\(legacy)").path),
      "an unreferenced legacy upload is kept in place")
  }

  func testFilesNewerThanLaunchAreNeverQuarantined() throws {
    let paths = AppPaths(root: try makeTempDirectory())
    try png.write(to: try url(paths, "5/AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE.png"))
    let result = RecoveryService.quarantineUnrecordedFiles(
      paths: paths, referenced: [], olderThan: Date().addingTimeInterval(-3600))
    XCTAssertTrue(result.files.isEmpty)
    XCTAssertNil(result.folder)
  }

  func testNamePatternSeparatesNativeFromLegacyFiles() {
    XCTAssertTrue(RecoveryService.isNativeStagedName("3F2A1B4C-0000-4D5E-8F90-ABCDEF123456.jpg"))
    XCTAssertFalse(RecoveryService.isNativeStagedName("dac76387edc84f8f81ecbe69166d8880.png"))
    XCTAssertFalse(RecoveryService.isNativeStagedName("3F2A1B4C-0000-4D5E-8F90-ABCDEF123456.txt"))
    XCTAssertFalse(RecoveryService.isNativeStagedName("my screenshot.png"))
  }

  private func url(_ paths: AppPaths, _ relative: String) throws -> URL {
    let file = paths.attachments.appendingPathComponent(relative)
    try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    return file
  }

  // MARK: Through the app

  @MainActor
  func testLaunchAfterAnInterruptedRestoreGetsTheDataBackAndSaysSo() async throws {
    let paths = AppPaths(root: try makeTempDirectory())
    do {
      let db = try AppDatabase(path: paths.database)
      _ = try await db.create(Application(company: "Precious", roleTitle: "R"))
      try await db.checkpoint()
    }
    // Simulate a crash right after the live database was moved aside.
    let previous = paths.staging.appendingPathComponent("previous-crash")
    try fm.createDirectory(at: previous, withIntermediateDirectories: true)
    let aside = previous.appendingPathComponent("job-hunter.sqlite")
    try fm.moveItem(at: paths.database, to: aside)
    let staged = paths.staging.appendingPathComponent("restore-crash/job-hunter.sqlite")
    try write("staged", staged)
    try journal(
      [(paths.database, aside), (staged, paths.database)], completed: 1,
      at: paths.staging.appendingPathComponent(StoreSwap.journalName))

    let state = makeAppState(paths: paths)
    XCTAssertNil(state.startupError)
    // Up to 5 s; the loop ends as soon as the alert appears.
    for _ in 0..<250 where state.alert == nil { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertEqual(state.alert?.title, "Recovered after an interrupted session")
    let names = try await XCTUnwrap(state.database).list().map(\.company)
    XCTAssertEqual(names, ["Precious"])
  }
}
