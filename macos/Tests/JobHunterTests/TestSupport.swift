import XCTest

@testable import JobHunter

extension XCTestCase {
  /// A fresh directory that is removed when the test finishes.
  func makeTempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "jh-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return url
  }

  func makeDatabase() throws -> AppDatabase {
    try AppDatabase(path: try makeTempDirectory().appendingPathComponent("job-hunter.sqlite"))
  }

  /// A preferences domain of its own, removed when the test finishes, so nothing a test saves (such as
  /// the list filter) reaches another test or the developer's own preferences.
  func makeDefaults() -> UserDefaults {
    let suite = "jh-test-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
    return defaults
  }

  /// An AppState on its own data folder and preferences.
  @MainActor func makeAppState(paths: AppPaths) -> AppState {
    AppState(paths: paths, defaults: makeDefaults())
  }
}

/// Builds a raw database file with arbitrary DDL, bypassing `AppDatabase`'s schema management.
func makeRawDatabase(at url: URL, _ statements: String) throws {
  let raw = try SQLiteDatabase(path: url)
  try raw.exec(statements)
}
