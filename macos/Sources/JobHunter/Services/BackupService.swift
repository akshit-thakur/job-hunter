import Foundation

/// One attachment recorded in a backup manifest.
public struct BackupEntry: Codable, Sendable, Equatable {
  public let path: String
  public let sha256: String
  public let bytes: Int
}

/// Backup manifest. Version 2 records real SHA-256 digests for the database and every attachment.
/// Version 1 (first native build) hex-encoded file contents instead; it is still readable for verification.
public struct BackupManifest: Codable, Sendable, Equatable {
  public let version: Int
  public let createdAt: String
  public let databaseFile: String
  public let databaseSHA256: String?
  public let attachments: [BackupEntry]
}

public struct RestoreResult: Sendable {
  public let applications: Int
  public let attachments: Int
  /// Where the replaced store was moved. It is never deleted automatically.
  public let previousStore: URL?
  /// Screenshot paths the restored database refers to that the backup did not contain.
  public var missingAttachments: [String] = []
}

public struct BackupService: Sendable {
  public static let manifestName = "manifest.json"
  public static let attachmentsFolder = "Attachments"

  public let databaseURL: URL
  public let attachmentsURL: URL
  public init(databaseURL: URL, attachmentsURL: URL) {
    self.databaseURL = databaseURL
    self.attachmentsURL = attachmentsURL
  }

  public enum BackupError: LocalizedError, Equatable {
    case invalid(String)
    case destinationExists
    public var errorDescription: String? {
      switch self {
      case .invalid(let detail): "Backup failed integrity verification: \(detail)"
      case .destinationExists: "A backup with that name already exists."
      }
    }
  }

  // MARK: Create

  /// Creates `JobHunter-Backup-<time>-<id>/` inside `destination`, verifies it, and returns its URL.
  /// The database is copied with SQLite's backup API, so unflushed write-ahead-log data is included.
  public func createBackup(destination: URL) throws -> URL {
    let fm = FileManager.default
    try fm.createDirectory(at: destination, withIntermediateDirectories: true)
    let name = Self.newFolderName()
    let folder = destination.appendingPathComponent(name, isDirectory: true)
    // Written under an "-incomplete" name and renamed only once verified, so a crash can never leave
    // something that looks like a finished backup. Leftovers are cleaned up on the next launch.
    let working = destination.appendingPathComponent(
      name + Self.incompleteSuffix, isDirectory: true)
    guard !fm.fileExists(atPath: folder.path), !fm.fileExists(atPath: working.path) else {
      throw BackupError.destinationExists
    }
    try fm.createDirectory(at: working, withIntermediateDirectories: false)
    do {
      let databaseName = AppPaths.databaseFileName
      let databaseCopy = working.appendingPathComponent(databaseName)
      try SQLiteDatabase.snapshot(from: databaseURL, to: databaseCopy)

      var entries: [BackupEntry] = []
      if fm.fileExists(atPath: attachmentsURL.path) {
        let target = working.appendingPathComponent(Self.attachmentsFolder, isDirectory: true)
        try fm.copyItem(at: attachmentsURL, to: target)
        for file in Self.files(under: target) {
          let relative = Self.relativePath(of: file, in: target)
          let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
          let digest = try Checksum.sha256(of: file)
          // Compared with the original, so a bad copy cannot vouch for itself.
          guard try Checksum.sha256(of: attachmentsURL.appendingPathComponent(relative)) == digest
          else { throw BackupError.invalid("Attachment \(relative) changed while it was copied.") }
          entries.append(
            BackupEntry(
              path: "\(Self.attachmentsFolder)/\(relative)", sha256: digest, bytes: size))
        }
      }
      let manifest = BackupManifest(
        version: 2, createdAt: Timestamp.now(), databaseFile: databaseName,
        databaseSHA256: try Checksum.sha256(of: databaseCopy),
        attachments: entries.sorted { $0.path < $1.path })
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      try encoder.encode(manifest).write(
        to: working.appendingPathComponent(Self.manifestName), options: .atomic)
      _ = try verify(working)
      try fm.moveItem(at: working, to: folder)
      return folder
    } catch {
      // A half-written backup is worse than none; this folder was created by this call.
      try? fm.removeItem(at: working)
      throw error
    }
  }

  public static let incompleteSuffix = "-incomplete"

  /// Removes backup folders that a crash left unfinished. Only folders this app names with the
  /// "-incomplete" suffix are touched; finished backups are never deleted.
  @discardableResult
  public static func removeIncompleteBackups(in folder: URL) -> [String] {
    let fm = FileManager.default
    let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
    var removed: [String] = []
    for name in names where name.hasPrefix("JobHunter-Backup-") && name.hasSuffix(incompleteSuffix)
    {
      if (try? fm.removeItem(at: folder.appendingPathComponent(name))) != nil {
        removed.append(name)
      }
    }
    return removed.sorted()
  }

  // MARK: Verify

  /// Decodes the manifest only, without checking any file. Use `verify` to check the backup.
  public static func readManifest(in backup: URL) throws -> BackupManifest {
    let manifestURL = backup.appendingPathComponent(manifestName)
    guard let data = try? Data(contentsOf: manifestURL) else {
      throw BackupError.invalid("manifest.json is missing.")
    }
    if let current = try? JSONDecoder().decode(BackupManifest.self, from: data) {
      return current
    } else if let old = try? JSONDecoder().decode(LegacyManifestV1.self, from: data) {
      return old.upgraded(in: backup)
    }
    throw BackupError.invalid("manifest.json is not readable.")
  }

  /// Re-reads every file and checks it against the manifest. Throws `BackupError.invalid` on any mismatch.
  @discardableResult
  public func verify(_ backup: URL) throws -> BackupManifest {
    let manifest = try Self.readManifest(in: backup)

    guard Self.isPlainFilename(manifest.databaseFile) else {
      throw BackupError.invalid("The manifest names an unsafe database path.")
    }
    let root = backup.resolvingSymlinksInPath()
    let databaseFile = backup.appendingPathComponent(manifest.databaseFile)
    guard FileManager.default.fileExists(atPath: databaseFile.path) else {
      throw BackupError.invalid("The database file is missing.")
    }
    // A restore renames these into the live store, so they must be real items inside the backup.
    for item in [databaseFile, backup.appendingPathComponent(Self.attachmentsFolder)] {
      let link = (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
      guard !link else {
        throw BackupError.invalid("\(item.lastPathComponent) is a link, not a file in the backup.")
      }
    }
    if manifest.version >= 2 {
      guard let expected = manifest.databaseSHA256,
        try Checksum.sha256(of: databaseFile) == expected
      else { throw BackupError.invalid("The database checksum does not match.") }
      let check = try SQLiteDatabase(path: databaseFile, readOnly: true)
      guard try check.integrityCheckPasses() else {
        throw BackupError.invalid("The backup database failed SQLite's integrity check.")
      }
    }

    for entry in manifest.attachments {
      guard Self.isSafeAttachmentPath(entry.path) else {
        throw BackupError.invalid("Unsafe attachment path \(entry.path).")
      }
      let file = backup.appendingPathComponent(entry.path)
      guard file.resolvingSymlinksInPath().path.hasPrefix(root.path + "/"),
        FileManager.default.fileExists(atPath: file.path)
      else { throw BackupError.invalid("Attachment \(entry.path) is missing.") }
      let actual =
        manifest.version >= 2
        ? try Checksum.sha256(of: file) : Self.legacyHexDigest(try Data(contentsOf: file))
      guard actual == entry.sha256 else {
        throw BackupError.invalid("Attachment \(entry.path) does not match its checksum.")
      }
    }
    return manifest
  }

  // MARK: Restore

  /// Verifies `backup`, stages it under `staging`, proves the staged copy opens, then swaps it in for the
  /// live store. The previous store is moved aside, never deleted, and put back if any step fails.
  /// The caller must have checkpointed and stopped using the live database first.
  public func restore(from backup: URL, staging: URL) throws -> RestoreResult {
    let fm = FileManager.default
    let manifest = try verify(backup)
    let staged = try stage(verified: manifest, from: backup, into: staging)

    // The validation connection must be closed before the file moves, or its write-ahead log would be
    // left behind in the staging folder. Closing the last connection checkpoints the log.
    let (applications, missing): (Int, [String]) = try {
      let check = try SQLiteDatabase(path: staged.appendingPathComponent(AppPaths.databaseFileName))
      // Version 1 manifests carry no database checksum, so this is the only full check for them.
      guard try check.integrityCheckPasses() else {
        throw BackupError.invalid("The backup database failed SQLite's integrity check.")
      }
      try Schema.prepare(check)
      let count = Int(try check.rows("SELECT COUNT(*) FROM applications").first?.int64(0) ?? 0)
      return (
        count,
        try Self.missingAttachments(
          in: check, root: staged.appendingPathComponent(Self.attachmentsFolder)))
    }()

    let stamp = Self.uniqueStamp()
    let previous = try StoreSwap.replace(
      liveDatabase: databaseURL, liveAttachments: attachmentsURL,
      withDatabase: staged.appendingPathComponent(AppPaths.databaseFileName),
      attachments: staged.appendingPathComponent(Self.attachmentsFolder),
      previousStoreFolder: staging.appendingPathComponent("previous-\(stamp)", isDirectory: true),
      journal: staging.appendingPathComponent(StoreSwap.journalName))
    try? fm.removeItem(at: staged)
    return RestoreResult(
      applications: applications, attachments: manifest.attachments.count,
      previousStore: previous, missingAttachments: missing)
  }

  /// Screenshot paths a backup's database refers to that the backup does not contain. They are reported,
  /// not fatal: a store that lost one file must still be backed up and restored.
  public static func missingAttachments(inBackup backup: URL) throws -> [String] {
    let manifest = try readManifest(in: backup)
    let database = try SQLiteDatabase(
      path: backup.appendingPathComponent(manifest.databaseFile), readOnly: true)
    return try missingAttachments(
      in: database, root: backup.appendingPathComponent(attachmentsFolder))
  }

  static func missingAttachments(in database: SQLiteDatabase, root: URL) throws -> [String] {
    let fm = FileManager.default
    return try database.rows("SELECT stored_path FROM application_images ORDER BY id")
      .compactMap { $0.string(0) }
      .filter {
        !AttachmentService.isConfined(storedPath: $0)
          || !fm.fileExists(atPath: root.appendingPathComponent($0).path)
      }
  }

  /// Copies a verified backup into a fresh `restore-<uuid>` folder under `staging`.
  public func stageRestore(from backup: URL, into staging: URL) throws -> URL {
    try stage(verified: try verify(backup), from: backup, into: staging)
  }

  /// Copies the database, the manifest and exactly the attachment files the manifest lists.
  private func stage(verified manifest: BackupManifest, from backup: URL, into staging: URL) throws
    -> URL
  {
    let fm = FileManager.default
    let target = staging.appendingPathComponent("restore-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: target, withIntermediateDirectories: true)
    do {
      try fm.copyItem(
        at: backup.appendingPathComponent(manifest.databaseFile),
        to: target.appendingPathComponent(AppPaths.databaseFileName))
      try fm.createDirectory(
        at: target.appendingPathComponent(Self.attachmentsFolder), withIntermediateDirectories: true)
      for entry in manifest.attachments {
        let destination = target.appendingPathComponent(entry.path)
        try fm.createDirectory(
          at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: backup.appendingPathComponent(entry.path), to: destination)
      }
      try fm.copyItem(
        at: backup.appendingPathComponent(Self.manifestName),
        to: target.appendingPathComponent(Self.manifestName))
    } catch {
      try? fm.removeItem(at: target)
      throw error
    }
    return target
  }

  // MARK: Helpers

  static let stampFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    return formatter
  }()

  /// The time to the second plus a short random id, so two runs in the same second never collide.
  static func uniqueStamp() -> String {
    "\(stampFormatter.string(from: Date()))-\(UUID().uuidString.prefix(8).lowercased())"
  }

  private static func newFolderName() -> String { "JobHunter-Backup-\(uniqueStamp())" }

  private static func files(under folder: URL) -> [URL] {
    let enumerator = FileManager.default.enumerator(
      at: folder, includingPropertiesForKeys: [.isRegularFileKey])
    return (enumerator?.compactMap { $0 as? URL } ?? []).filter {
      (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }
  }

  private static func relativePath(of file: URL, in folder: URL) -> String {
    let base = folder.resolvingSymlinksInPath().path + "/"
    let full = file.resolvingSymlinksInPath().path
    return full.hasPrefix(base) ? String(full.dropFirst(base.count)) : file.lastPathComponent
  }

  private static func isPlainFilename(_ name: String) -> Bool {
    !name.isEmpty && !name.contains("/") && name != ".." && name != "."
  }

  private static func isSafeAttachmentPath(_ path: String) -> Bool {
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    return !path.hasPrefix("/") && parts.first == Substring(attachmentsFolder)
      && !parts.contains("..") && !parts.contains("")
  }

  /// The first native build's "checksum": the file's bytes as hex. Kept only to verify old backups.
  private static func legacyHexDigest(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
  }
}

/// Manifest shape written by the first native build.
private struct LegacyManifestV1: Decodable {
  let version: Int
  let createdAt: String
  let databaseFile: String
  let attachments: [String]
  let checksums: [String: String]

  func upgraded(in backup: URL) -> BackupManifest {
    BackupManifest(
      version: 1, createdAt: createdAt, databaseFile: databaseFile, databaseSHA256: nil,
      attachments: attachments.map {
        BackupEntry(path: $0, sha256: checksums[$0] ?? "", bytes: 0)
      })
  }
}
