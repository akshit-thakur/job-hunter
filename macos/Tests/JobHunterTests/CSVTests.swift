import XCTest

@testable import JobHunter

final class CSVTests: XCTestCase {
  private func parse(_ text: String) throws -> [ImportRecord] {
    try ApplicationCSV.parse(Data(text.utf8))
  }

  func testExportThenImportRoundTripsHardCases() throws {
    let original = [
      Application(
        id: 1, company: "Acme, Inc.", roleTitle: "Engineer \"Platform\"", location: "Pune",
        workMode: .remote, source: .linkedin, jdURL: "https://x.test/a?b=1,2",
        salaryMin: 0, salaryMax: 1_500_000.5, status: .applied,
        jobDescription: "Line one\nLine two\r\nLine three, with comma",
        appliedDate: "2026-08-01", notes: "héllo 🙂"),
      Application(id: 2, company: "Plain", roleTitle: "Role"),
    ]
    let records = try ApplicationCSV.parse(ApplicationCSV.export(original))
    XCTAssertEqual(records.count, 2)
    let first = records[0].application
    XCTAssertEqual(first.company, "Acme, Inc.")
    XCTAssertEqual(first.roleTitle, "Engineer \"Platform\"")
    XCTAssertEqual(first.jobDescription, "Line one\nLine two\r\nLine three, with comma")
    XCTAssertEqual(first.notes, "héllo 🙂")
    XCTAssertEqual(first.salaryMin, 0)
    XCTAssertEqual(first.salaryMax, 1_500_000.5)
    XCTAssertEqual(first.status, .applied)
    XCTAssertEqual(records[0].explicitID, 1)
    XCTAssertEqual(records[1].application.company, "Plain")
  }

  func testExportWritesUnrecognisedLegacyValuesAsStored() throws {
    var legacy = Application(id: 1, company: "A", roleTitle: "R")
    legacy.unrecognized = ["status": "ghosted", "source": "angellist", "work_mode": "remote-first"]
    let text = String(decoding: ApplicationCSV.export([legacy]), as: UTF8.self)
    let row = text.components(separatedBy: "\r\n")[1].components(separatedBy: ",")
    let column = { (name: String) in row[ApplicationCSV.headers.firstIndex(of: name)!] }
    XCTAssertEqual(column("status"), "ghosted")
    XCTAssertEqual(column("source"), "angellist")
    XCTAssertEqual(column("work_mode"), "remote-first")
  }

  func testExportQuotesAFieldWhoseOnlyLineBreakIsCRLF() throws {
    // Notes written by the web form use "\r\n", which Swift sees as one Character.
    let data = ApplicationCSV.export([Application(id: 1, company: "A", roleTitle: "R", notes: "one\r\ntwo")])
    let text = String(decoding: data, as: UTF8.self)
    XCTAssertTrue(text.contains("\"one\r\ntwo\""))
    let records = try ApplicationCSV.parse(data)
    XCTAssertEqual(records.count, 1)
    XCTAssertEqual(records[0].application.notes, "one\r\ntwo")
  }

  func testCRLFFilesAreSplitIntoRows() throws {
    // Swift treats "\r\n" as one Character; the parser must still see two rows.
    let records = try parse("company,role_title\r\nA,One\r\nB,Two\r\n")
    XCTAssertEqual(records.map(\.application.company), ["A", "B"])
  }

  func testLFAndBareCRLineEndingsWork() throws {
    XCTAssertEqual(try parse("company,role_title\nA,One\nB,Two").count, 2)
    XCTAssertEqual(try parse("company,role_title\rA,One\rB,Two").count, 2)
  }

  func testTrailingNewlinesDoNotCreateAPhantomRow() throws {
    XCTAssertEqual(try parse("company,role_title\nA,One\n").count, 1)
    XCTAssertEqual(try parse("company,role_title\nA,One\n\n\n").count, 1)
    XCTAssertEqual(try parse("company,role_title\r\nA,One\r\n\r\n").count, 1)
  }

  func testBlankAndAllEmptyRowsAreSkipped() throws {
    XCTAssertEqual(try parse("company,role_title\n,\nA,One\n , \n").count, 1)
  }

  func testByteOrderMarkAndHeaderCaseAndWhitespaceAreIgnored() throws {
    let records = try parse("\u{FEFF} Company ,ROLE_TITLE\nA,One\n")
    XCTAssertEqual(records.first?.application.company, "A")
    XCTAssertEqual(records.first?.application.roleTitle, "One")
  }

  func testLegacyHeaderAliasesAreRecognised() throws {
    let record = try XCTUnwrap(
      try parse(
        "company,title,job_url,mode,jd\nAcme,Dev,https://acme.test/j,Hybrid,Build things\n"
      ).first)
    XCTAssertEqual(record.application.roleTitle, "Dev")
    XCTAssertEqual(record.application.jdURL, "https://acme.test/j")
    XCTAssertEqual(record.application.workMode, .hybrid)
    XCTAssertEqual(record.application.jobDescription, "Build things")
    let alt = try XCTUnwrap(
      try parse("company,role,url,description\nAcme,Dev,https://a.test,Desc\n").first)
    XCTAssertEqual(alt.application.roleTitle, "Dev")
    XCTAssertEqual(alt.application.jobDescription, "Desc")
  }

  func testSourceIsInferredFromTheURLAndFlagged() throws {
    let record = try XCTUnwrap(
      try parse("company,role_title,url\nAcme,Dev,https://www.linkedin.com/jobs/1\n").first)
    XCTAssertEqual(record.application.source, .linkedin)
    XCTAssertTrue(record.provided.contains(.source))
    XCTAssertNotNil(record.inferred[.source])
  }

  func testExplicitSourceBeatsInference() throws {
    let record = try XCTUnwrap(
      try parse("company,role_title,url,source\nAcme,Dev,https://linkedin.com/j,referral\n").first)
    XCTAssertEqual(record.application.source, .referral)
    XCTAssertNil(record.inferred[.source])
  }

  func testUnrecognisedEnumValuesAreReportedNotCoerced() throws {
    let record = try XCTUnwrap(
      try parse("company,role_title,status,work_mode\nA,R,Interviewing,Moon\n").first)
    XCTAssertEqual(record.problems.count, 2)
    XCTAssertFalse(record.provided.contains(.status))
  }

  func testStatusSpellingVariantsAreAccepted() throws {
    let record = try XCTUnwrap(try parse("company,role_title,status\nA,R,HR Screen\n").first)
    XCTAssertEqual(record.application.status, .hrScreen)
    XCTAssertTrue(record.problems.isEmpty)
  }

  func testSalaryZeroIsKeptAndBadNumbersAreRejected() throws {
    let zero = try XCTUnwrap(try parse("company,role_title,salary_min\nA,R,0\n").first)
    XCTAssertEqual(zero.application.salaryMin, 0)
    XCTAssertTrue(zero.provided.contains(.salaryMin))
    for bad in ["nan", "inf", "-5", "abc"] {
      let record = try XCTUnwrap(try parse("company,role_title,salary_max\nA,R,\(bad)\n").first)
      XCTAssertEqual(record.problems.count, 1, bad)
    }
    let grouped = try XCTUnwrap(
      try parse("company,role_title,salary_max\nA,R,\"1,200,000\"\n").first)
    XCTAssertEqual(grouped.application.salaryMax, 1_200_000)
  }

  func testExportNeutralisesSpreadsheetFormulas() throws {
    let data = ApplicationCSV.export([
      Application(company: "=HYPERLINK(\"x\")", roleTitle: "+1", notes: "@cmd", ),
      Application(company: "Normal-Co", roleTitle: "-dash"),
    ])
    let text = String(decoding: data, as: UTF8.self)
    XCTAssertTrue(text.contains("\t=HYPERLINK"))
    XCTAssertTrue(text.contains("\t+1"))
    XCTAssertTrue(text.contains("\t@cmd"))
    XCTAssertTrue(text.contains("Normal-Co"))
    XCTAssertTrue(text.contains("\t-dash"))
    // The guard is undone on import, so formulas are not stored with the tab.
    let back = try ApplicationCSV.parse(data)
    XCTAssertEqual(back.first?.application.company, "=HYPERLINK(\"x\")")
    XCTAssertEqual(back.first?.application.notes, "@cmd")
  }

  func testExportDoesNotGuardNumbersOrDates() {
    let text = String(
      decoding: ApplicationCSV.export([
        Application(company: "A", roleTitle: "R", salaryMin: 5, appliedDate: "2026-01-02")
      ]), as: UTF8.self)
    XCTAssertFalse(text.contains("\t"))
  }

  func testMalformedInputIsRejectedClearly() {
    XCTAssertThrowsError(try ApplicationCSV.parse(Data([0xFF, 0xFE, 0x00, 0x41]))) {
      XCTAssertEqual($0 as? CSVError, .notUTF8)
    }
    XCTAssertThrowsError(try parse("company,role_title\n\"A,One\n")) {
      XCTAssertEqual($0 as? CSVError, .unterminatedQuote)
    }
    XCTAssertThrowsError(try parse("foo,bar\n1,2\n")) {
      XCTAssertEqual($0 as? CSVError, .noRecognisedColumns)
    }
    XCTAssertEqual(try parse("").count, 0)
  }

  func testRowNumbersCountDataRowsFromOne() throws {
    let records = try parse("company,role_title\nA,One\nB,Two\n")
    XCTAssertEqual(records.map(\.rowNumber), [1, 2])
  }

  func testInvalidExplicitIDIsReported() throws {
    let record = try XCTUnwrap(try parse("id,company,role_title\nabc,A,R\n").first)
    XCTAssertEqual(record.problems.count, 1)
    XCTAssertNil(record.explicitID)
  }
}

final class JSONImportTests: XCTestCase {
  private func parse(_ json: String) throws -> [ImportRecord] {
    try ApplicationJSON.parse(Data(json.utf8))
  }

  func testScraperShapeIsNormalisedLikeTheLegacyImporter() throws {
    let record = try XCTUnwrap(
      try parse(
        """
        [{"title":"Senior Engineer | Globex Corporation","job_url":"https://www.linkedin.com/jobs/9",
          "status":"Application rejected","work_type":"Hybrid (3 days)","job_id":"J-9",
          "timestamp":"Applied 3 days ago","location":"Mumbai"}]
        """
      ).first)
    let app = record.application
    XCTAssertEqual(app.roleTitle, "Senior Engineer")
    XCTAssertEqual(app.company, "Globex Corporation")
    XCTAssertEqual(app.status, .rejected)
    XCTAssertEqual(app.workMode, .hybrid)
    XCTAssertEqual(app.source, .linkedin)
    XCTAssertEqual(app.location, "Mumbai")
    XCTAssertEqual(
      app.notes, "Job ID: J-9\nOriginal status: Application rejected\nTimestamp: Applied 3 days ago"
    )
  }

  func testAppliedDateImpliesAppliedStatusWhenNoneGiven() throws {
    let record = try XCTUnwrap(
      try parse(
        """
        {"title":"Dev at Acme","applied_date":"2026-05-01","job_url":"https://acme.test/x"}
        """
      ).first)
    XCTAssertEqual(record.application.status, .applied)
    XCTAssertEqual(record.application.company, "Acme")
  }

  func testExplicitUnsupportedStatusIsKeptSoTheReviewFlagsIt() throws {
    let record = try XCTUnwrap(
      try parse(#"[{"title":"Dev | Acme","status":"Ghosted"}]"#).first)
    XCTAssertEqual(record.problems.count, 1)
  }

  func testClosedPostingMapsToClosed() throws {
    let record = try XCTUnwrap(
      try parse(#"[{"title":"Dev | Acme","status":"No longer accepting applications"}]"#).first)
    XCTAssertEqual(record.application.status, .closed)
  }

  func testCanonicalSnakeCaseObjectsAlsoImport() throws {
    let record = try XCTUnwrap(
      try parse(
        #"[{"company":"Acme","role_title":"Dev","salary_min":0,"status":"offer","work_mode":"remote"}]"#
      ).first)
    XCTAssertEqual(record.application.status, .offer)
    XCTAssertEqual(record.application.salaryMin, 0)
    XCTAssertEqual(record.application.workMode, .remote)
  }

  func testRejectsNonObjectPayloads() {
    XCTAssertThrowsError(try parse("42")) {
      XCTAssertEqual($0 as? JSONImportError, .unsupportedShape)
    }
    XCTAssertThrowsError(try parse("[1,2]"))
    XCTAssertThrowsError(try parse("{not json"))
  }

  func testTitleSplittingSeparators() {
    XCTAssertEqual(ApplicationJSON.splitTitle("Dev - Acme").company, "Acme")
    XCTAssertEqual(ApplicationJSON.splitTitle("Dev at Acme").role, "Dev")
    XCTAssertEqual(ApplicationJSON.splitTitle("Dev @ Acme").company, "Acme")
    XCTAssertEqual(ApplicationJSON.splitTitle("Just a title").role, "Just a title")
    XCTAssertNil(ApplicationJSON.splitTitle("Just a title").company)
  }
}

final class SourceInferenceTests: XCTestCase {
  func testKnownHostsAndSubdomains() {
    XCTAssertEqual(SourceInference.source(from: "https://www.linkedin.com/jobs/1"), .linkedin)
    XCTAssertEqual(SourceInference.source(from: "https://in.linkedin.com/jobs/1"), .linkedin)
    XCTAssertEqual(SourceInference.source(from: "https://www.naukri.com/x"), .naukri)
    XCTAssertEqual(SourceInference.source(from: "https://uk.indeed.com/x"), .indeed)
    XCTAssertEqual(SourceInference.source(from: "https://wellfound.com/x"), .jobBoard)
    XCTAssertEqual(
      SourceInference.source(from: "https://boards.greenhouse.io/acme"), .companyPortal)
    XCTAssertEqual(
      SourceInference.source(from: "https://acme.wd1.myworkdayjobs.com/x"), .companyPortal)
  }

  func testLookalikeHostsAreNotMistakenForKnownOnes() {
    XCTAssertEqual(SourceInference.source(from: "https://notlinkedin.com/jobs"), .companySite)
    XCTAssertEqual(SourceInference.source(from: "https://linkedin.com.evil.test/x"), .companySite)
    XCTAssertEqual(SourceInference.source(from: "https://example.com/linkedin.com"), .companySite)
  }

  func testSchemeLessAndBlankInput() {
    XCTAssertEqual(SourceInference.source(from: "linkedin.com/jobs/1"), .linkedin)
    XCTAssertEqual(SourceInference.source(from: "acme.com/careers"), .companySite)
    XCTAssertNil(SourceInference.source(from: nil))
    XCTAssertNil(SourceInference.source(from: ""))
    XCTAssertNil(SourceInference.source(from: "   "))
    XCTAssertNil(SourceInference.source(from: "not a url with spaces"))
  }

  func testCaptureServiceUsesTheSameRules() {
    XCTAssertEqual(CaptureService().inferredSource(from: "https://www.indeed.com/x"), .indeed)
    XCTAssertEqual(CaptureService().inferredSource(from: ""), .other)
  }
}
