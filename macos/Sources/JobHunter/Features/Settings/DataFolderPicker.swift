import AppKit

/// Lets the user point JobHunter at another data folder, for example one restored from Time Machine.
@MainActor enum DataFolderPicker {
  static func choose(for state: AppState) {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.prompt = "Use This Folder"
    panel.message =
      "Choose a JobHunter data folder: the one that contains Data, Attachments and Backups."
    guard panel.runModal() == .OK, var folder = panel.url else { return }

    // Accept the Data folder itself, or the database file's folder, as well as the root.
    if folder.lastPathComponent == "Data",
      FileManager.default.fileExists(
        atPath: folder.appendingPathComponent(AppPaths.databaseFileName).path)
    {
      folder = folder.deletingLastPathComponent()
    }
    let fm = FileManager.default
    if fm.fileExists(atPath: folder.appendingPathComponent(BackupService.manifestName).path),
      fm.fileExists(atPath: folder.appendingPathComponent(AppPaths.databaseFileName).path)
    {
      let note = NSAlert()
      note.messageText = "This is a JobHunter backup, not a data folder."
      note.informativeText =
        "To bring its data back, use Restore Backup in Import / Export (or on the start-up screen)."
      note.runModal()
      return
    }
    switch outcome(for: folder) {
    case .open: break
    case .refuse(let problem):
      let note = NSAlert()
      note.messageText = "JobHunter can't use this folder."
      note.informativeText = problem
      note.runModal()
      return
    case .offerNewStore:
      let ask = NSAlert()
      ask.messageText = "There is no JobHunter data in this folder."
      ask.informativeText =
        "JobHunter can start a new, empty store here. Your current data stays where it is."
      ask.addButton(withTitle: "Start a New Store Here")
      ask.addButton(withTitle: "Cancel")
      guard ask.runModal() == .alertFirstButtonReturn else { return }
    }
    if isCloudSynced(folder) {
      let warn = NSAlert()
      warn.messageText = "This folder is synced by a cloud service."
      warn.informativeText = cloudWarning
      warn.addButton(withTitle: "Use It Anyway")
      warn.addButton(withTitle: "Cancel")
      guard warn.runModal() == .alertFirstButtonReturn else { return }
    }
    state.useDataFolder(folder)
  }

  enum Outcome: Equatable {
    /// The folder holds a store.
    case open
    /// A fresh folder: a new store may be started there, if the user agrees.
    case offerNewStore
    /// The folder has been used but its store is missing or damaged; nothing may be built over it.
    case refuse(String)
  }

  nonisolated static func outcome(for folder: URL) -> Outcome {
    let paths = AppPaths(root: folder)
    if paths.hasStore { return .open }
    if let problem = paths.missingStoreProblem() { return .refuse(problem) }
    return .offerNewStore
  }

  static let cloudWarning =
    "A sync service can upload the database while JobHunter is writing it, or bring back an older "
    + "copy, and the store can be damaged. A folder on this Mac, backed up with Create Backup or "
    + "Time Machine, is safer."

  /// iCloud Drive and the File Provider services (Dropbox, Google Drive, OneDrive…) keep their folders
  /// under these two places.
  nonisolated static func isCloudSynced(
    _ folder: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser
  ) -> Bool {
    let path = folder.standardizedFileURL.path + "/"
    return ["Library/Mobile Documents", "Library/CloudStorage"].contains {
      path.hasPrefix(home.appendingPathComponent($0).standardizedFileURL.path + "/")
    }
  }
}
