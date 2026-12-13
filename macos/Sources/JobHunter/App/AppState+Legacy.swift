import AppKit
import SwiftUI

extension AppState {
  private static let offeredKey = "legacyImportOffered"

  /// Asks for the original database (and its uploads folder), then migrates it.
  func chooseLegacyDataToImport() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = true
    panel.allowsOtherFileTypes = true
    panel.prompt = "Import"
    panel.message =
      "Choose the original JobHunter database (db/job_tracker.db) or the folder of its checkout."
    if let suggested = LegacyMigrationService.suggestedDatabase() {
      panel.directoryURL = suggested.deletingLastPathComponent()
    }
    guard panel.runModal() == .OK, let chosen = panel.url else { return }
    guard let database = LegacyMigrationService.database(in: chosen) else {
      inform(
        "No job_tracker.db was found in \(chosen.lastPathComponent). Choose the database file, or the "
          + "checkout folder that contains db/job_tracker.db.", title: "Nothing to import")
      return
    }

    var uploads = LegacyMigrationService.guessUploads(for: database)
    if uploads == nil {
      let ask = NSAlert()
      ask.messageText = "Where are the screenshots?"
      ask.informativeText =
        "No uploads folder was found next to the database. Choose it to bring the screenshots along, or import without them."
      ask.addButton(withTitle: "Choose Uploads Folder…")
      ask.addButton(withTitle: "Import Without Screenshots")
      if ask.runModal() == .alertFirstButtonReturn {
        let folder = NSOpenPanel()
        folder.canChooseFiles = false
        folder.canChooseDirectories = true
        folder.prompt = "Choose"
        if folder.runModal() == .OK { uploads = folder.url }
      }
    }
    Task { await importLegacy(databaseURL: database, uploadsURL: uploads) }
  }

  func importLegacy(databaseURL: URL, uploadsURL: URL?) async {
    guard let current = database else { return }
    do {
      let existing = try await current.list(ApplicationFilter(visibility: .all, sort: .recentlyUpdated)).count
      if existing > 0 {
        let confirm = NSAlert()
        confirm.messageText = "Replace the \(existing) applications in this app?"
        confirm.informativeText =
          "The original data is copied into a new store. What is here now is moved aside, not deleted, and its location is shown afterwards. The original is not changed."
        confirm.addButton(withTitle: "Replace")
        confirm.addButton(withTitle: "Cancel")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
      }
      let service = LegacyMigrationService(paths: paths)
      let report = try await replaceStore {
        try await Task.detached {
          try service.migrate(databaseURL: databaseURL, uploadsURL: uploadsURL)
        }.value
      }

      let count = { (table: String) in report.tables.first { $0.table == table }?.native ?? 0 }
      var lines = [
        "Imported \(count("applications")) applications, \(count("application_events")) activity entries and \(count("application_images")) screenshots (\(report.attachmentFilesCopied) files).",
        "The original was not changed.",
      ]
      lines += report.warnings
      if let previous = report.previousStore { lines.append("Previous data kept at \(previous)") }
      if let file = report.reportFile { lines.append("Report: \(file)") }
      inform(lines.joined(separator: "\n\n"), title: "Import complete")
    } catch {
      report(error)
    }
  }

  /// On the very first launch with an empty store, offer to bring the original data across once.
  /// Skipped when `JOBHUNTER_HOME` redirects the data, which means this is a test or experiment.
  func offerLegacyImportIfNeeded() async {
    guard ProcessInfo.processInfo.environment["JOBHUNTER_HOME"] == nil,
      !UserDefaults.standard.bool(forKey: Self.offeredKey), let database,
      (try? await database.list(ApplicationFilter(visibility: .all, sort: .recentlyUpdated)).isEmpty) == true
    else { return }
    UserDefaults.standard.set(true, forKey: Self.offeredKey)

    let offer = NSAlert()
    offer.messageText = "Bring your existing JobHunter data?"
    offer.informativeText =
      "If you used the Docker version, JobHunter can copy its applications, history and screenshots into this app. The original stays exactly as it is. You can also do this later in Settings."
    offer.addButton(withTitle: "Choose Database…")
    offer.addButton(withTitle: "Not Now")
    if offer.runModal() == .alertFirstButtonReturn { chooseLegacyDataToImport() }
  }
}
