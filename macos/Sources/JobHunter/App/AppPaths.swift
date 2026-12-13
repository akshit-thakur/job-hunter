import Foundation

/// Single source of truth for where JobHunter keeps its data (SRS DB-04).
/// Everything lives under `~/Library/Application Support/JobHunter/`; nothing is stored in the app bundle.
public struct AppPaths: Sendable {
  public let root: URL
  /// True when the folder came from the user's saved choice. Such a folder must already exist: if it
  /// does not, it is probably on a drive that is not connected, and nothing may be created in its place.
  public let isChosenFolder: Bool
  public var data: URL { root.appendingPathComponent("Data", isDirectory: true) }
  public var database: URL { data.appendingPathComponent(Self.databaseFileName) }
  /// The database file name, also used inside backups and staging folders.
  public static let databaseFileName = "job-hunter.sqlite"
  public var attachments: URL { root.appendingPathComponent("Attachments", isDirectory: true) }
  public var backups: URL { root.appendingPathComponent("Backups", isDirectory: true) }
  public var staging: URL { root.appendingPathComponent("Staging", isDirectory: true) }
  public var migrationReports: URL {
    root.appendingPathComponent("MigrationReports", isDirectory: true)
  }

  public init(root: URL, isChosenFolder: Bool = false) {
    self.root = root
    self.isChosenFolder = isChosenFolder
  }

  /// Preferences shared with the browser helper, which runs as a separate process.
  public static let sharedDefaultsSuite = "com.jobhunter.shared"
  public static let dataFolderKey = "dataFolderPath"

  public static var defaultRoot: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("JobHunter", isDirectory: true)
  }

  /// Where data lives, in order of precedence: the `JOBHUNTER_HOME` environment variable (tests and
  /// experiments), a folder the user chose in the app, then the standard Application Support folder.
  public static func resolve(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    defaults: UserDefaults? = UserDefaults(suiteName: sharedDefaultsSuite)
  ) -> AppPaths {
    if let override = environment["JOBHUNTER_HOME"], !override.isEmpty {
      return AppPaths(root: URL(fileURLWithPath: override, isDirectory: true))
    }
    if let chosen = defaults?.string(forKey: dataFolderKey), !chosen.isEmpty {
      return AppPaths(root: URL(fileURLWithPath: chosen, isDirectory: true), isChosenFolder: true)
    }
    return AppPaths(root: defaultRoot)
  }

  public static var standard: AppPaths { resolve() }

  /// Whether the data folder was chosen by the user rather than being the default.
  public var isCustom: Bool {
    root.standardizedFileURL.path != Self.defaultRoot.standardizedFileURL.path
  }

  /// True when the folder already holds a JobHunter database: a file at least as big as SQLite's
  /// smallest header page. An empty or cut-short file is not a store, and nothing may be built over it.
  public var hasStore: Bool { databaseSize.map { $0 >= Self.minimumDatabaseSize } ?? false }

  static let minimumDatabaseSize = 512

  /// The database file's size in bytes, or `nil` when there is no such file.
  var databaseSize: Int? {
    (try? FileManager.default.attributesOfItem(atPath: database.path))?[.size]
      .flatMap { ($0 as? NSNumber)?.intValue }
  }

  /// A message when the database is missing from a folder that has been used before, which means data
  /// was lost or moved. Opening would silently create an empty store beside what is left, so the app must
  /// stop and ask instead (SRS 6.3). A genuinely fresh folder has none of this and returns `nil`.
  public func missingStoreProblem() -> String? {
    let fm = FileManager.default
    guard !hasStore else { return nil }
    if let size = databaseSize {
      return "The JobHunter database \(database.path) is empty or cut short (\(size) bytes). "
        + "The app has not built a new store over it. Restore a backup, or put a good copy of "
        + "\(database.lastPathComponent) in its place, then press Try Again."
    }
    if isChosenFolder && !fm.fileExists(atPath: root.path) {
      return "The data folder \(root.path) is not available. If it is on an external or network "
        + "drive, connect it and press Try Again, or choose another data folder."
    }
    let evidence = usageEvidence()
    guard !evidence.isEmpty else { return nil }
    return "The JobHunter database is missing, but this folder has been used before: it has "
      + evidence.joined(separator: ", ") + ". The app has not created a new empty database. "
      + "Restore the file \(database.lastPathComponent) into \(data.path), or restore a backup."
  }

  /// The data folder, or its nearest parent that exists, for "Show in Finder". Nothing is created: a
  /// missing chosen folder must stay missing until its drive is back.
  public var nearestExistingFolder: URL {
    var folder = root.standardizedFileURL
    while !FileManager.default.fileExists(atPath: folder.path), folder.pathComponents.count > 1 {
      folder = folder.deletingLastPathComponent()
    }
    return folder
  }

  /// What in the folder shows that JobHunter has used it, in words for the message above.
  func usageEvidence() -> [String] {
    let fm = FileManager.default
    func hasFiles(_ folder: URL) -> Bool {
      let files = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
      return (files?.compactMap { $0 as? URL } ?? []).contains {
        (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
          && $0.lastPathComponent != ".DS_Store"
      }
    }
    var found: [String] = []
    if fm.fileExists(atPath: data.path) { found.append("a Data folder") }
    if hasFiles(attachments) { found.append("saved screenshots in \(attachments.path)") }
    if hasFiles(backups) { found.append("backups") }
    if hasFiles(staging) { found.append("earlier stores or import copies in Staging") }
    if hasFiles(migrationReports) { found.append("migration reports") }
    if fm.fileExists(atPath: root.appendingPathComponent("browser-stats.json").path) {
      found.append("browser statistics")
    }
    if fm.fileExists(atPath: root.appendingPathComponent(AutosaveToken.fileName).path) {
      found.append("the browser helper's autosave key")
    }
    return found
  }
}
