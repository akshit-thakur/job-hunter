import Foundation
import SQLite3

/// `SQLITE_TRANSIENT` tells SQLite to copy bound text immediately, so the Swift string's lifetime does not matter.
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum DatabaseError: LocalizedError, Equatable {
  case open(String)
  case query(String)
  case notFound(String)
  case unsupportedSchema(String)
  case staleEdit
  case duplicateImport
  case closed

  public var errorDescription: String? {
    switch self {
    case .open(let detail): "Unable to open the JobHunter database. \(detail)"
    case .query(let detail): detail
    case .notFound(let detail): detail
    case .unsupportedSchema(let detail): detail
    case .staleEdit:
      "This application changed since you opened it. Reload it and apply your edit again."
    case .duplicateImport: "This import was already committed."
    case .closed: "The JobHunter database was closed while it was being replaced. Try again."
    }
  }
}

/// A create refused because an active application has the same company and role.
public struct DuplicateApplication: Error, Sendable {
  public let existing: Application
}

/// One result row with tolerant typed accessors. SQL NULL, or a value of another type, reads as `nil`.
struct Row {
  let values: [Any]
  func string(_ index: Int) -> String? { values[index] as? String }
  func int64(_ index: Int) -> Int64? { values[index] as? Int64 }
  func double(_ index: Int) -> Double? {
    if let value = values[index] as? Double { return value }
    if let value = values[index] as? Int64 { return Double(value) }
    return nil
  }
}

/// Thin owner of one SQLite connection. Not thread-safe by itself: `AppDatabase` (an actor) serialises access.
final class SQLiteDatabase {
  private var handle: OpaquePointer?
  private var transactionDepth = 0

  init(path: URL, readOnly: Bool = false) throws {
    var opened: OpaquePointer?
    let flags = readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE)
    let result = sqlite3_open_v2(path.path, &opened, flags | SQLITE_OPEN_FULLMUTEX, nil)
    guard result == SQLITE_OK else {
      let detail = opened.map { String(cString: sqlite3_errmsg($0)) } ?? "Out of memory."
      sqlite3_close(opened)  // SQLite allocates a handle even when open fails.
      throw DatabaseError.open(detail)
    }
    handle = opened
    sqlite3_busy_timeout(opened, 5000)
  }

  deinit { sqlite3_close(handle) }

  /// Closes the connection now rather than at deinit. Every later call throws `DatabaseError.closed`
  /// instead of reaching a file that may have moved. Safe to call more than once.
  func close() {
    guard let open = handle else { return }
    sqlite3_close(open)
    handle = nil
  }

  private func openHandle() throws -> OpaquePointer {
    guard let handle else { throw DatabaseError.closed }
    return handle
  }

  var lastInsertRowID: Int64 { sqlite3_last_insert_rowid(handle) }

  private var message: String { String(cString: sqlite3_errmsg(handle)) }

  /// Runs one or more statements without parameters or results.
  func exec(_ sql: String) throws {
    guard sqlite3_exec(try openHandle(), sql, nil, nil, nil) == SQLITE_OK else {
      throw DatabaseError.query(message)
    }
  }

  /// Runs a single parameterised statement that returns no rows.
  func run(_ sql: String, _ args: [Any?] = []) throws {
    let statement = try prepare(sql, args)
    defer { sqlite3_finalize(statement) }
    let result = sqlite3_step(statement)
    guard result == SQLITE_DONE || result == SQLITE_ROW else { throw DatabaseError.query(message) }
  }

  /// Runs a single parameterised query and returns every row.
  func rows(_ sql: String, _ args: [Any?] = []) throws -> [Row] {
    let statement = try prepare(sql, args)
    defer { sqlite3_finalize(statement) }
    var output: [Row] = []
    while true {
      let result = sqlite3_step(statement)
      if result == SQLITE_DONE { break }
      guard result == SQLITE_ROW else { throw DatabaseError.query(message) }
      var values: [Any] = []
      for column in 0..<sqlite3_column_count(statement) {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_NULL: values.append(NSNull())
        case SQLITE_INTEGER: values.append(sqlite3_column_int64(statement, column))
        case SQLITE_FLOAT: values.append(sqlite3_column_double(statement, column))
        default:
          values.append(
            sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "")
        }
      }
      output.append(Row(values: values))
    }
    return output
  }

  func integrityCheckPasses() throws -> Bool {
    try rows("PRAGMA integrity_check").first?.string(0) == "ok"
  }

  /// Runs `body` in one `BEGIN IMMEDIATE` transaction. Nested calls join the outer transaction.
  func transaction<T>(_ body: () throws -> T) throws -> T {
    if transactionDepth > 0 { return try body() }
    try exec("BEGIN IMMEDIATE")
    transactionDepth = 1
    defer { transactionDepth = 0 }
    do {
      let value = try body()
      try exec("COMMIT")
      return value
    } catch {
      try? exec("ROLLBACK")
      throw error
    }
  }

  /// Writes a transactionally consistent copy of a live database, including pages that still sit in its
  /// write-ahead log, to a single standalone file. Safe to call while the source is open elsewhere.
  static func snapshot(from source: URL, to destination: URL) throws {
    var sourceHandle: OpaquePointer?
    var destinationHandle: OpaquePointer?
    defer {
      sqlite3_close(sourceHandle)
      sqlite3_close(destinationHandle)
    }
    guard
      sqlite3_open_v2(
        source.path, &sourceHandle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        == SQLITE_OK
    else { throw DatabaseError.open("Cannot read \(source.lastPathComponent) for backup.") }
    guard
      sqlite3_open_v2(
        destination.path, &destinationHandle,
        SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK
    else { throw DatabaseError.open("Cannot create the backup database.") }
    sqlite3_busy_timeout(sourceHandle, 5000)
    guard let backup = sqlite3_backup_init(destinationHandle, "main", sourceHandle, "main") else {
      throw DatabaseError.query(String(cString: sqlite3_errmsg(destinationHandle)))
    }
    var result = SQLITE_OK
    var attempts = 0
    repeat {
      result = sqlite3_backup_step(backup, -1)
      if result == SQLITE_BUSY || result == SQLITE_LOCKED {
        attempts += 1
        sqlite3_sleep(100)
      }
    } while (result == SQLITE_BUSY || result == SQLITE_LOCKED) && attempts < 50
    sqlite3_backup_finish(backup)
    guard result == SQLITE_DONE else {
      throw DatabaseError.query("Backup copy failed (SQLite code \(result)).")
    }
    sqlite3_close(destinationHandle)
    destinationHandle = nil
    // The copied header still says "write-ahead log". Reopen so SQLite sees that and rewrites the file
    // as a single self-contained database. The connection is closed before the leftovers are removed.
    do {
      let finished = try SQLiteDatabase(path: destination)
      guard try finished.rows("PRAGMA journal_mode=DELETE").first?.string(0) == "delete" else {
        throw DatabaseError.query("Could not finalise the backup database.")
      }
    }
    // Reopening a header that says WAL creates a shared-memory file that is not unlinked when the mode
    // flips. It is meaningless for a rollback-journal database, so remove it. A real WAL must not exist.
    try? FileManager.default.removeItem(atPath: destination.path + "-shm")
    if FileManager.default.fileExists(atPath: destination.path + "-wal") {
      throw DatabaseError.query("The backup database still has a write-ahead log.")
    }
  }

  private func prepare(_ sql: String, _ args: [Any?]) throws -> OpaquePointer? {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(try openHandle(), sql, -1, &statement, nil) == SQLITE_OK else {
      throw DatabaseError.query(message)
    }
    for (offset, value) in args.enumerated() {
      let index = Int32(offset + 1)
      let result: Int32
      switch value {
      case nil, is NSNull: result = sqlite3_bind_null(statement, index)
      case let value as Int64: result = sqlite3_bind_int64(statement, index, value)
      case let value as Int: result = sqlite3_bind_int64(statement, index, Int64(value))
      case let value as Double: result = sqlite3_bind_double(statement, index, value)
      case let value as Bool: result = sqlite3_bind_int64(statement, index, value ? 1 : 0)
      case let value as String:
        result = sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
      default:
        result = sqlite3_bind_text(statement, index, "\(value!)", -1, SQLITE_TRANSIENT)
      }
      guard result == SQLITE_OK else {
        sqlite3_finalize(statement)
        throw DatabaseError.query(message)
      }
    }
    return statement
  }
}
