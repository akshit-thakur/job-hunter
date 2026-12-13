import XCTest

@testable import JobHunter

/// The website's own CSV export (every status, source and work mode, an inactive row, a salary, a
/// note with a line break and formula-like cells), with the `id` column removed as the README says.
/// It must import here with no row refused. Regenerate it from `web/app/csv_export.py` if the
/// columns ever change.
final class CrossAppCSVTests: XCTestCase {
  static let webExport = "company,role_title,location,work_mode,source,jd_url,salary_min,salary_max,status,job_description,applied_date,notes,created_at,updated_at,inactive_at\r\nWeb Co 10,Role 10,,remote,other,https://jobs.example/10,,,applied,,2026-11-02,,2026-11-25T21:00:28+05:30,2026-11-25T21:00:28+05:30,\r\nWeb Co 9,Role 9,Pune,unknown,network,https://jobs.example/9,,,saved,,,,2026-11-25T21:00:28+05:30,2026-11-25T21:00:28+05:30,\r\nWeb Co 8,Role 8,,freelance,upwork,https://jobs.example/8,,,closed,,2026-11-09,,2026-11-25T21:00:28+05:30,2026-11-25T21:00:28+05:30,\r\nWeb Co 7,Role 7,Pune,onsite,company_portal,https://jobs.example/7,,,withdrawn,,2026-11-08,,2026-11-25T21:00:28+05:30,2026-11-25T21:00:28+05:30,\r\nWeb Co 6,Role 6,,hybrid,indeed,https://jobs.example/6,,,rejected,,2026-11-07,,2026-11-25T21:00:28+05:30,2026-11-25T21:00:28+05:30,\r\nWeb Co 5,Role 5,Pune,remote,naukri,https://jobs.example/5,,,offer,,2026-11-06,,2026-11-25T21:00:28+05:30,2026-11-25T21:00:28+05:30,\r\nWeb Co 4,Role 4,,unknown,recruiter,https://jobs.example/4,,,final_round,,2026-11-05,,2026-11-25T21:00:28+05:30,2026-11-25T21:00:28+05:30,\r\nWeb Co 3,Role 3,Pune,freelance,job_board,https://jobs.example/3,,,tech_round,,2026-11-04,,2026-11-25T21:00:28+05:30,2026-11-25T21:00:28+05:30,\r\nWeb Co 2,Role 2,,onsite,referral,https://jobs.example/2,,,hr_screen,,2026-11-03,,2026-11-25T21:00:28+05:30,2026-11-25T21:00:28+05:30,2026-11-25T21:00:28+05:30\r\nWeb Co 1,\"\t=HYPERLINK(\"\"x\"\")\",Pune,hybrid,company_site,https://jobs.example/1,,,applied,,2026-11-02,\"\t+cmd, -minus, @at\",2026-11-25T21:00:28+05:30,2026-11-25T21:00:28+05:30,\r\nWeb Co 0,Role 0,,remote,linkedin,https://jobs.example/0,1200000.0,1800000.0,saved,\t=SUM(A1:A2),,\"first line\nsecond line\",2026-11-25T21:00:28+05:30,2026-11-25T21:00:28+05:30,\r\n"

  func testTheWebsitesExportImportsWithNoRowRefused() async throws {
    let records = try ApplicationCSV.parse(Data(Self.webExport.utf8))
    XCTAssertEqual(records.count, 11)
    XCTAssertEqual(records.flatMap(\.problems), [])
    let candidates = ImportService.preview(records, existing: [])
    XCTAssertEqual(candidates.filter { $0.kind != .create }.compactMap(\.issue), [])
    XCTAssertTrue(candidates.allSatisfy { $0.kind == .create })

    let db = try makeDatabase()
    let (changes, skipped, _) = ImportService.approvedChanges(from: candidates)
    let report = try await db.commitImport(changes, skipped: skipped, token: "web")
    XCTAssertEqual(report.created, 11)

    let all = try await db.list(ApplicationFilter(visibility: .all, sort: .company))
    XCTAssertEqual(Set(all.map(\.status)), Set(ApplicationStatus.allCases))
    XCTAssertEqual(Set(all.compactMap(\.source)), Set(ApplicationSource.allCases))
    XCTAssertEqual(Set(all.compactMap(\.workMode)), Set(WorkMode.allCases))
    XCTAssertEqual(all.filter { $0.inactiveAt != nil }.map(\.company), ["Web Co 2"])
    let first = try XCTUnwrap(all.first { $0.company == "Web Co 0" })
    XCTAssertEqual(first.salaryMin, 1_200_000)
    XCTAssertEqual(first.notes, "first line\nsecond line")
    XCTAssertEqual(first.jobDescription, "=SUM(A1:A2)", "the export's formula guard is undone")
    XCTAssertEqual(all.first { $0.company == "Web Co 1" }?.roleTitle, "=HYPERLINK(\"x\")")
  }
}
