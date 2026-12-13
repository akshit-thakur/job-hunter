import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension AppState {
  func exportCSV() {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = "jobhunter-applications.csv"
    panel.allowedContentTypes = [.commaSeparatedText]
    panel.message = "Exports application fields only. Use Create Backup for a complete copy."
    guard panel.runModal() == .OK, let url = panel.url else { return }
    Task {
      guard let database else { return }
      do {
        // Newest change first, like the web app's export.
        let records = try await database.list(
          ApplicationFilter(visibility: .all, sort: .recentlyUpdated))
        try await Task.detached {
          try ApplicationCSV.export(records).write(to: url, options: .atomic)
        }.value
        inform("Exported \(records.count) applications to \(url.lastPathComponent).")
      } catch { report(error) }
    }
  }

  func createBackup() {
    let paths = self.paths
    try? FileManager.default.createDirectory(at: paths.backups, withIntermediateDirectories: true)
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.directoryURL = paths.backups
    panel.prompt = "Create Backup Here"
    panel.message = "A new, uniquely named backup folder is created inside the folder you choose."
    guard panel.runModal() == .OK, let destination = panel.url else { return }
    guard let database else { return }
    Task {
      do {
        let service = BackupService(databaseURL: database.path, attachmentsURL: paths.attachments)
        // createBackup verifies every checksum before it names the folder as finished, so the
        // manifest only needs reading here, not a second verification on the main thread.
        let (folder, manifest, missing) = try await Task.detached {
          let folder = try service.createBackup(destination: destination)
          return (
            folder, try BackupService.readManifest(in: folder),
            try BackupService.missingAttachments(inBackup: folder))
        }.value
        inform(
          "Backup created and verified (\(manifest.attachments.count) attachment files):\n"
            + folder.path + Self.missingNote(missing), title: "Backup complete")
      } catch { report(error) }
    }
  }

  func restoreBackup() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.directoryURL = paths.backups
    panel.prompt = "Choose Backup"
    panel.message = "Choose a JobHunter-Backup folder."
    guard panel.runModal() == .OK, let backup = panel.url else { return }

    let confirm = NSAlert()
    confirm.messageText = "Replace current data with this backup?"
    confirm.informativeText =
      "Your current data is moved aside, not deleted, and its location is shown afterwards."
    confirm.addButton(withTitle: "Restore")
    confirm.addButton(withTitle: "Cancel")
    guard confirm.runModal() == .alertFirstButtonReturn else { return }

    Task {
      do {
        let result = try await restore(from: backup)
        inform(
          "Restored \(result.applications) applications and \(result.attachments) attachment files."
            + (result.previousStore.map { "\nPrevious data kept at \($0.path)" } ?? "")
            + Self.missingNote(result.missingAttachments),
          title: "Restore complete")
      } catch { report(error) }
    }
  }

  /// Replaces the live store with `backup`. The store is closed first and `database` is nil until the
  /// swap is done, so nothing (an autosave from the browser, say) can write into the store being moved
  /// aside. On failure the original store, left in place by the swap, is reopened.
  @discardableResult
  func restore(from backup: URL) async throws -> RestoreResult {
    // An interrupted swap's journal is the only record of where its files went; a new swap would
    // overwrite it.
    let journal = paths.staging.appendingPathComponent(StoreSwap.journalName)
    guard !FileManager.default.fileExists(atPath: journal.path) else {
      throw DatabaseError.open(
        "An interrupted restore or import has not been undone yet (see \(journal.path)). Finish that first.")
    }
    return try await replaceStore {
      let paths = self.paths
      let service = BackupService(databaseURL: paths.database, attachmentsURL: paths.attachments)
      return try await Task.detached { try service.restore(from: backup, staging: paths.staging) }
        .value
    }
  }

  /// A warning listing screenshots the database refers to but whose files are not there.
  static func missingNote(_ missing: [String]) -> String {
    guard !missing.isEmpty else { return "" }
    let shown = missing.prefix(5).joined(separator: "\n")
    let more = missing.count > 5 ? "\n…and \(missing.count - 5) more" : ""
    return "\n\n\(missing.count) screenshot file(s) the data refers to are missing:\n\(shown)\(more)"
  }

  /// Closes the store, runs `swap` (which moves the store's files), then opens whatever is live
  /// afterwards and reloads, whether `swap` succeeded or not.
  /// Also runs without an open store: restoring a backup is how the startup error screen recovers.
  func replaceStore<T: Sendable>(_ swap: () async throws -> T) async throws -> T {
    if let current = database {
      database = nil
      await current.close()
    }
    let outcome: Result<T, Error>
    do { outcome = .success(try await swap()) } catch { outcome = .failure(error) }
    // Through openStore, so a swap that could not be fully undone is recovered or reported, never
    // papered over with a fresh empty store.
    openStore()
    if let problem = startupError { throw DatabaseError.open(problem) }
    await reload()
    return try outcome.get()
  }
}
