import Foundation

/// What startup recovery found and did. Shown to the user once when it is not empty.
struct RecoveryReport: Equatable {
  var swap: StoreSwap.Recovery?
  var removedIncompleteBackups: [String] = []
  var removedRestoreCopies = 0
  var quarantined: [String] = []
  var quarantineFolder: URL?

  var isEmpty: Bool {
    swap == nil && removedIncompleteBackups.isEmpty && removedRestoreCopies == 0
      && quarantined.isEmpty
  }

  var summary: String {
    var lines: [String] = []
    switch swap {
    case .rolledBack(let count)?:
      lines.append(
        "A restore or import was interrupted. Your data was put back as it was before (\(count) items moved back)."
      )
    case .completed?:
      lines.append("A restore or import had finished just before the app stopped. It is complete.")
    case .incomplete(let count)?:
      lines.append(
        "A restore or import was interrupted and \(count) item(s) could not be moved back. Nothing was deleted."
      )
    case nil: break
    }
    if !removedIncompleteBackups.isEmpty {
      lines.append(
        "Removed \(removedIncompleteBackups.count) unfinished backup folder(s). Finished backups were not touched."
      )
    }
    if removedRestoreCopies > 0 {
      lines.append("Removed \(removedRestoreCopies) leftover restore copy folder(s).")
    }
    if !quarantined.isEmpty, let folder = quarantineFolder {
      lines.append(
        "\(quarantined.count) screenshot file(s) were saved but never recorded, probably because the app stopped mid-way. They were moved to \(folder.path)."
      )
    }
    return lines.joined(separator: "\n\n")
  }
}

/// Repairs what an interrupted session can leave behind (SRS REL-02, FR-12). It never deletes user data:
/// unfinished backups and restore copies are our own scratch work, and unrecorded screenshots are moved,
/// not removed.
enum RecoveryService {
  /// Runs before the database is opened.
  static func beforeOpening(_ paths: AppPaths) -> RecoveryReport {
    var report = RecoveryReport()
    let fm = FileManager.default
    report.swap = StoreSwap.recover(
      journal: paths.staging.appendingPathComponent(StoreSwap.journalName))
    report.removedIncompleteBackups = BackupService.removeIncompleteBackups(in: paths.backups)
    // A swap that could not be undone may still need what is in these folders.
    if case .incomplete = report.swap { return report }
    let staged = (try? fm.contentsOfDirectory(atPath: paths.staging.path)) ?? []
    for name in staged where name.hasPrefix("restore-") {
      if (try? fm.removeItem(at: paths.staging.appendingPathComponent(name))) != nil {
        report.removedRestoreCopies += 1
      }
    }
    return report
  }

  /// Native file names are an uppercase UUID plus an image extension. Legacy uploads use 32 lowercase
  /// hex digits, so an unreferenced legacy file is never mistaken for an interrupted native one.
  private static let nativeName = try! NSRegularExpression(
    pattern: "^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}\\.(png|jpg|gif|webp)$")

  static func isNativeStagedName(_ name: String) -> Bool {
    nativeName.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
  }

  /// Moves native-staged files that no image row references into `Staging/quarantine-<time>/`.
  /// Only files older than `cutoff` are considered, so a screenshot being attached right now is safe.
  static func quarantineUnrecordedFiles(
    paths: AppPaths, referenced: Set<String>, olderThan cutoff: Date
  ) -> (files: [String], folder: URL?) {
    let fm = FileManager.default
    let root = paths.attachments
    guard
      let enumerator = fm.enumerator(
        at: root, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey])
    else { return ([], nil) }
    let base = root.resolvingSymlinksInPath().path + "/"
    var candidates: [(URL, String)] = []
    for case let file as URL in enumerator {
      guard
        let values = try? file.resourceValues(forKeys: [
          .isRegularFileKey, .contentModificationDateKey,
        ]),
        values.isRegularFile == true, isNativeStagedName(file.lastPathComponent),
        (values.contentModificationDate ?? .distantFuture) < cutoff
      else { continue }
      let full = file.resolvingSymlinksInPath().path
      guard full.hasPrefix(base) else { continue }
      let relative = String(full.dropFirst(base.count))
      if !referenced.contains(relative) { candidates.append((file, relative)) }
    }
    guard !candidates.isEmpty else { return ([], nil) }

    let stamp = BackupService.stampFormatter.string(from: Date())
    let folder = paths.staging.appendingPathComponent("quarantine-\(stamp)", isDirectory: true)
    var moved: [String] = []
    for (file, relative) in candidates {
      let target = folder.appendingPathComponent(relative)
      do {
        try fm.createDirectory(
          at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: file, to: target)
        moved.append(relative)
      } catch { continue }
    }
    return (moved.sorted(), moved.isEmpty ? nil : folder)
  }
}
