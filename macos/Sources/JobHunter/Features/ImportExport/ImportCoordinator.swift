import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Drives one import review: parse a file, preview it against the store, then commit what was approved.
@MainActor final class ImportCoordinator: ObservableObject {
  @Published var candidates = [ImportCandidate]()
  @Published var report: ImportReport?
  @Published var error: String?
  @Published var fileName: String?
  @Published var isWorking = false
  @Published var backupLocation: URL?

  private let state: AppState
  /// Identifies this review. A token can be committed once, which makes a double-click harmless.
  private var token = UUID().uuidString
  /// The store the file was reviewed against. Committing to any other (after a data-folder switch or a
  /// restore) could apply its updates to unrelated applications.
  private var reviewedStore: AppDatabase?

  init(state: AppState) { self.state = state }

  var committableCount: Int { candidates.filter { $0.selected && $0.isSelectable }.count }
  var canCommit: Bool { !isWorking && report == nil && committableCount > 0 }

  func count(_ kind: ImportCandidate.Kind) -> Int { candidates.filter { $0.kind == kind }.count }

  func chooseFile() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.commaSeparatedText, .json]
    panel.message = "Choose a CSV or JSON file to review."
    guard panel.runModal() == .OK, let url = panel.url else { return }
    Task { await load(url) }
  }

  func load(_ url: URL) async {
    isWorking = true
    defer { isWorking = false }
    error = nil
    report = nil
    backupLocation = nil
    do {
      let records = try await Task.detached { () throws -> [ImportRecord] in
        let data = try Data(contentsOf: url)
        return url.pathExtension.lowercased() == "json"
          ? try ApplicationJSON.parse(data) : try ApplicationCSV.parse(data)
      }.value
      guard let database = state.database else {
        throw DatabaseError.query("The JobHunter database is not available.")
      }
      let existing = try await database.list(ApplicationFilter(visibility: .all, sort: .recentlyUpdated))
      candidates = ImportService.preview(records, existing: existing)
      reviewedStore = database
      fileName = url.lastPathComponent
      token = UUID().uuidString
      if records.isEmpty { error = "The file has no importable rows." }
    } catch {
      candidates = []
      fileName = nil
      self.error = error.localizedDescription
    }
  }

  /// Backs up first, then writes every approved row in one transaction. On any failure nothing is written.
  func commit() {
    let (changes, skipped, errors) = ImportService.approvedChanges(from: candidates)
    guard !changes.isEmpty, !isWorking, report == nil, let database = state.database else {
      return
    }
    guard database === reviewedStore else {
      error =
        "The data changed to another store since this file was reviewed, so nothing was imported. "
        + "Choose the file again to review it against the current data."
      return
    }
    isWorking = true
    error = nil
    Task {
      defer { isWorking = false }
      do {
        let paths = state.paths
        let service = BackupService(
          databaseURL: database.path, attachmentsURL: paths.attachments)
        let backup = try await Task.detached {
          try service.createBackup(destination: paths.backups)
        }.value
        backupLocation = backup
        report = try await database.commitImport(
          changes, skipped: skipped, errors: errors, token: token)
        candidates = []
        await state.reload()
      } catch DatabaseError.staleEdit {
        error =
          "Some applications changed after this file was reviewed, so nothing was imported. "
          + "Choose the file again to review it against the current data."
      } catch {
        self.error = "\(error.localizedDescription) Nothing was imported."
      }
    }
  }
}
