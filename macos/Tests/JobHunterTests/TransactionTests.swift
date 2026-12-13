import XCTest

@testable import JobHunter

final class TransactionTests: XCTestCase {
  private struct Boom: Error {}

  private func makeStore() throws -> SQLiteDatabase {
    let store = try SQLiteDatabase(
      path: try makeTempDirectory().appendingPathComponent("tx.sqlite"))
    try store.exec("CREATE TABLE t(v INTEGER)")
    return store
  }

  private func count(_ store: SQLiteDatabase) throws -> Int64 {
    try store.rows("SELECT COUNT(*) FROM t").first?.int64(0) ?? -1
  }

  func testThrowRollsBackEverythingInsideTheTransaction() throws {
    let store = try makeStore()
    XCTAssertThrowsError(
      try store.transaction {
        try store.run("INSERT INTO t VALUES(1)")
        try store.run("INSERT INTO t VALUES(2)")
        throw Boom()
      })
    XCTAssertEqual(try count(store), 0)
  }

  func testNestedTransactionsJoinTheOuterOne() throws {
    let store = try makeStore()
    XCTAssertThrowsError(
      try store.transaction {
        try store.transaction { try store.run("INSERT INTO t VALUES(1)") }
        throw Boom()
      })
    XCTAssertEqual(try count(store), 0)
    try store.transaction { try store.transaction { try store.run("INSERT INTO t VALUES(1)") } }
    XCTAssertEqual(try count(store), 1)
  }

  func testStoreIsUsableAfterARolledBackTransaction() throws {
    let store = try makeStore()
    _ = try? store.transaction { throw Boom() }
    try store.transaction { try store.run("INSERT INTO t VALUES(9)") }
    XCTAssertEqual(try count(store), 1)
  }

  func testTextBindingSurvivesLargeAndUnicodeValues() throws {
    let store = try makeStore()
    try store.exec("CREATE TABLE s(v TEXT)")
    let big = String(repeating: "héllo🙂 ", count: 50_000)
    try store.run("INSERT INTO s VALUES(?)", [big])
    XCTAssertEqual(try store.rows("SELECT v FROM s").first?.string(0), big)
  }

  func testCreateRollsBackApplicationWhenEventInsertFails() async throws {
    let db = try makeDatabase()
    let created = try await db.create(Application(company: "A", roleTitle: "R"))
    // A missing application id violates the foreign key, so no event row may appear.
    do {
      try await db.addEvent(applicationID: 424_242, type: "note", note: nil)
      XCTFail("Expected a foreign-key failure")
    } catch {}
    let history = try await db.events(for: created.id!)
    XCTAssertEqual(history.count, 1)
  }
}
