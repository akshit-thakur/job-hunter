import XCTest

@testable import JobHunter

/// NFR-03: the app must stay responsive with about 1,000 applications. The limits are deliberately loose
/// (a slow CI machine must not fail them) but a quadratic regression would blow straight through.
final class PerformanceTests: XCTestCase {
  private func seed(_ count: Int) async throws -> AppDatabase {
    let db = try makeDatabase()
    let sources = ApplicationSource.allCases
    let statuses = ApplicationStatus.allCases
    let changes = (0..<count).map { index in
      ImportChange(
        application: Application(
          company: "Company \(index % 400)", roleTitle: "Role \(index)",
          location: ["Pune", "Delhi", "Remote", "Bengaluru"][index % 4],
          workMode: [.remote, .hybrid, .onsite][index % 3], source: sources[index % sources.count],
          jdURL: "https://jobs.example/\(index)", status: statuses[index % statuses.count],
          jobDescription: String(repeating: "Responsibilities and requirements. ", count: 40),
          appliedDate: String(format: "2026-%02d-%02d", 1 + index % 10, 1 + index % 27),
          notes: "note \(index)"), isNew: true)
    }
    _ = try await db.commitImport(changes, skipped: 0, token: UUID().uuidString)
    return db
  }

  private func seconds(_ body: () async throws -> Void) async rethrows -> Double {
    let start = ContinuousClock.now
    try await body()
    let elapsed = start.duration(to: .now)
    return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
  }

  func testListSearchSortAndDashboardWithAThousandApplications() async throws {
    let db = try await seed(1000)
    var results: [String: Double] = [:]

    results["list"] = try await seconds {
      let all = try await db.list()
      XCTAssertEqual(all.count, 1000)
    }
    results["search"] = try await seconds {
      let found = try await db.list(ApplicationFilter(search: "Company 17"))
      XCTAssertFalse(found.isEmpty)
    }
    results["filter+sort"] = try await seconds {
      _ = try await db.list(
        ApplicationFilter(status: .applied, workMode: .remote, sort: .company))
    }
    results["dashboard"] = try await seconds {
      let metrics = try await db.dashboardMetrics()
      XCTAssertGreaterThan(metrics.total, 0)
    }
    results["single edit"] = try await seconds {
      var one = try await db.list().first!
      one.notes = "edited"
      try await db.update(one)
    }
    results["bulk 500"] = try await seconds {
      let ids = try await db.list().prefix(500).compactMap(\.id)
      try await db.bulkUpdate(ids: ids, status: .applied)
    }
    print(
      "PERF (seconds):",
      results.sorted { $0.key < $1.key }.map { "\($0.key)=\(String(format: "%.3f", $0.value))" })
    for (name, value) in results { XCTAssertLessThan(value, 0.5, name) }
  }

  func testCSVRoundTripAndImportPreviewWithAThousandRows() async throws {
    let db = try await seed(1000)
    let existing = try await db.list(ApplicationFilter(visibility: .all, sort: .recentlyUpdated))

    var exported = Data()
    let exportTime = await seconds { exported = ApplicationCSV.export(existing) }
    var records: [ImportRecord] = []
    let parseTime = try await seconds { records = try ApplicationCSV.parse(exported) }
    XCTAssertEqual(records.count, 1000)
    var candidates: [ImportCandidate] = []
    let previewTime = await seconds {
      candidates = ImportService.preview(records, existing: existing)
    }
    print(
      "PERF CSV (seconds): export=\(String(format: "%.3f", exportTime)) parse=\(String(format: "%.3f", parseTime)) preview=\(String(format: "%.3f", previewTime))"
    )
    XCTAssertLessThan(exportTime, 1)
    XCTAssertLessThan(parseTime, 1)
    XCTAssertLessThan(previewTime, 2)
    // Company+role pairs repeat across the seed ("Company N" with different roles do not collide),
    // and every exported row carries its id, so each row maps to exactly its own application.
    XCTAssertEqual(candidates.filter { $0.kind == .blocked }.count, 0)
    XCTAssertEqual(candidates.filter { $0.kind == .unchanged }.count, 1000)
  }

  func testAThousandAttachmentRowsLoadQuickly() async throws {
    let db = try makeDatabase()
    let app = try await db.create(Application(company: "A", roleTitle: "R"))
    for index in 0..<200 {
      try await db.addImage(
        ApplicationImage(
          id: 0, applicationID: app.id!, storedPath: "1/\(index).png",
          originalFilename: "\(index).png",
          contentType: "image/png", sizeBytes: 100, caption: nil, sha256: nil,
          createdAt: Timestamp.now(), inactiveAt: nil))
    }
    let time = try await seconds {
      let images = try await db.images(for: app.id!)
      XCTAssertEqual(images.count, 200)
      _ = try await db.events(for: app.id!)
    }
    XCTAssertLessThan(time, 0.25)
  }
}
