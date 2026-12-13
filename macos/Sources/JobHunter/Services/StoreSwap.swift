import Foundation

/// Replaces the live database and attachments with a staged copy. The old store is moved aside, never
/// deleted, and is moved back if any step fails. Callers must close or checkpoint the live database first.
///
/// Before the first move, the planned moves are written to a journal. If the app dies part-way, the next
/// launch calls `recover(journal:)`, which finishes nothing and guesses nothing: it either confirms every
/// move happened or puts every moved item back where it was.
enum StoreSwap {
  static let journalName = "swap-journal.json"

  struct Move: Codable, Equatable {
    let from: String
    let to: String
  }

  struct Journal: Codable {
    let startedAt: String
    let moves: [Move]
    /// How many moves are known to be done. Updated after every move, because one path can be both the
    /// source of an early move and the target of a later one, so the file system alone is ambiguous.
    var completed: Int = 0
  }

  enum Recovery: Equatable {
    /// Every move had happened; only the journal was left behind.
    case completed
    /// The swap stopped part-way and the moved items were put back.
    case rolledBack(Int)
    /// The swap stopped part-way and putting the moved items back failed; this many are still moved.
    /// The journal is kept so nothing is forgotten, and the store must not be opened.
    case incomplete(Int)
  }

  typealias Mover = @Sendable (_ from: String, _ to: String) throws -> Void
  static let fileManagerMove: Mover = { try FileManager.default.moveItem(atPath: $0, toPath: $1) }

  /// Returns the folder that now holds the previous store, or `nil` if there was nothing to move aside.
  static func replace(
    liveDatabase: URL, liveAttachments: URL, withDatabase stagedDatabase: URL,
    attachments stagedAttachments: URL?, previousStoreFolder previous: URL, journal: URL,
    move: Mover = fileManagerMove
  ) throws -> URL? {
    let fm = FileManager.default
    var planned: [Move] = []
    for suffix in ["", "-wal", "-shm"] {
      let live = liveDatabase.path + suffix
      if fm.fileExists(atPath: live) {
        planned.append(
          Move(
            from: live,
            to: previous.appendingPathComponent((live as NSString).lastPathComponent).path))
      }
    }
    if fm.fileExists(atPath: liveAttachments.path) {
      planned.append(
        Move(from: liveAttachments.path, to: previous.appendingPathComponent("Attachments").path))
    }
    let movesAside = !planned.isEmpty
    planned.append(Move(from: stagedDatabase.path, to: liveDatabase.path))
    if let stagedAttachments, fm.fileExists(atPath: stagedAttachments.path) {
      planned.append(Move(from: stagedAttachments.path, to: liveAttachments.path))
    }

    try fm.createDirectory(
      at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
    var record = Journal(startedAt: Timestamp.now(), moves: planned)
    try JSONEncoder().encode(record).write(to: journal, options: .atomic)

    var done: [Move] = []
    do {
      if movesAside { try fm.createDirectory(at: previous, withIntermediateDirectories: true) }
      try fm.createDirectory(
        at: liveDatabase.deletingLastPathComponent(), withIntermediateDirectories: true)
      for step in planned {
        try move(step.from, step.to)
        done.append(step)
        record.completed = done.count
        try JSONEncoder().encode(record).write(to: journal, options: .atomic)
      }
      if !fm.fileExists(atPath: liveAttachments.path) {
        try fm.createDirectory(at: liveAttachments, withIntermediateDirectories: true)
      }
    } catch {
      // Undo in reverse, stopping at the first move that cannot be undone: later ones depend on it.
      while let step = done.last, (try? move(step.to, step.from)) != nil { done.removeLast() }
      if done.isEmpty {
        if !movesAside { try? fm.removeItem(at: previous) }
        try? fm.removeItem(at: journal)
      } else {
        // Keep the journal, saying what is still moved, so the next launch can finish putting it back.
        record.completed = done.count
        try? JSONEncoder().encode(record).write(to: journal, options: .atomic)
      }
      throw error
    }
    try? fm.removeItem(at: journal)
    return movesAside ? previous : nil
  }

  /// Resolves a swap that was interrupted by a crash or power loss. Returns `nil` when there is no journal.
  static func recover(journal: URL) -> Recovery? {
    let fm = FileManager.default
    guard let data = try? Data(contentsOf: journal),
      let record = try? JSONDecoder().decode(Journal.self, from: data)
    else {
      if fm.fileExists(atPath: journal.path) { try? fm.removeItem(at: journal) }
      return nil
    }
    // Moves before `completed` are done. The next one may also be done if the app stopped between the
    // rename and the journal update; at that point no later move had run, so its paths are reliable.
    var done = min(max(record.completed, 0), record.moves.count)
    if done < record.moves.count {
      let next = record.moves[done]
      if fm.fileExists(atPath: next.to) && !fm.fileExists(atPath: next.from) { done += 1 }
    }
    if done == record.moves.count {
      try? fm.removeItem(at: journal)
      return .completed
    }
    let moved = done
    for move in record.moves.prefix(moved).reversed() {
      try? fm.createDirectory(
        at: URL(fileURLWithPath: move.from).deletingLastPathComponent(),
        withIntermediateDirectories: true)
      guard (try? fm.moveItem(atPath: move.to, toPath: move.from)) != nil else { break }
      done -= 1
    }
    if done > 0 {
      var kept = record
      kept.completed = done
      try? JSONEncoder().encode(kept).write(to: journal, options: .atomic)
      return .incomplete(done)
    }
    try? fm.removeItem(at: journal)
    return .rolledBack(moved)
  }
}
