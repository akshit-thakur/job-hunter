import XCTest

@testable import JobHunter

final class ReleaseValidationTests: XCTestCase {
  func testBrowserDraftAcceptsOnlyQuickAddURL() throws {
    let url = URL(
      string:
        "jobhunter://quick-add?company=Acme&role=AI%20Engineer&url=https%3A%2F%2Facme.test%2Fjob&notes=From%20browser"
    )!
    let draft = CaptureDraft(url: url)
    XCTAssertEqual(draft?.company, "Acme")
    XCTAssertEqual(draft?.role, "AI Engineer")
    XCTAssertEqual(draft?.url, "https://acme.test/job")
    XCTAssertNil(CaptureDraft(url: URL(string: "https://example.com")!))
  }
}
