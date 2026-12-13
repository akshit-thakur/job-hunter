import XCTest

@testable import JobHunter

/// Behaviour added to match the web version of JobHunter (personal-job-hunter `web/`).

final class DuplicateCandidateTests: XCTestCase {
  func testMatchesCompanyAndRoleIgnoringCaseAndSpaces() async throws {
    let db = try makeDatabase()
    let first = try await db.create(Application(company: "Acme", roleTitle: "Dev"))
    _ = try await db.create(Application(company: "acme", roleTitle: "DEV"))
    let found = try await db.duplicateCandidate(company: "  ACME ", roleTitle: "dev ")
    XCTAssertEqual(found?.id, first.id, "the oldest match wins")
    let none = try await db.duplicateCandidate(company: "Acme", roleTitle: "Designer")
    XCTAssertNil(none)
  }

  func testInactiveApplicationsAndBlankInputAreNotDuplicates() async throws {
    let db = try makeDatabase()
    let record = try await db.create(Application(company: "Acme", roleTitle: "Dev"))
    try await db.setInactive(id: record.id!, inactive: true)
    let inactive = try await db.duplicateCandidate(company: "Acme", roleTitle: "Dev")
    XCTAssertNil(inactive)
    let blank = try await db.duplicateCandidate(company: " ", roleTitle: "Dev")
    XCTAssertNil(blank)
  }
}

final class SortAndVisibilityTests: XCTestCase {
  private func setUpdated(_ db: AppDatabase, _ id: Int64?, _ stamp: String) async throws {
    let path = await db.path
    try SQLiteDatabase(path: path).run(
      "UPDATE applications SET updated_at=? WHERE id=?", [stamp, id])
  }

  func testRawValuesNeverChangeBecauseSavedFiltersUseThem() {
    XCTAssertEqual(
      ApplicationSort.allCases.map(\.rawValue),
      [
        "applied_status_updated", "recently_updated", "applied_date", "company", "status",
        "location_asc",
      ])
    XCTAssertEqual(ApplicationVisibility.allCases.map(\.rawValue), ["active", "inactive", "all"])
    XCTAssertEqual(ApplicationFilter().sort, .appliedStatusUpdated)
    XCTAssertEqual(ApplicationFilter().visibility, .active)
  }

  func testDefaultSortIsAppliedDateThenStatusThenOldestUpdate() async throws {
    let db = try makeDatabase()
    func make(_ company: String, _ status: ApplicationStatus, _ date: String?) async throws
      -> Application
    {
      try await db.create(
        Application(company: company, roleTitle: "R", status: status, appliedDate: date))
    }
    let newer = try await make("Newer", .hrScreen, "2026-10-02")
    let olderEdit = try await make("OlderEdit", .applied, "2026-10-01")
    let laterEdit = try await make("LaterEdit", .applied, "2026-10-01")
    let rejected = try await make("Rejected", .rejected, "2026-10-01")
    let undated = try await make("Undated", .saved, nil)
    try await setUpdated(db, olderEdit.id, "2026-10-01T09:00:00+05:30")
    try await setUpdated(db, laterEdit.id, "2026-10-03T09:00:00+05:30")
    let order = try await db.list().map(\.company)
    XCTAssertEqual(order, ["Newer", "OlderEdit", "LaterEdit", "Rejected", "Undated"])
    _ = (newer, rejected, undated)
  }

  func testCompanySortBreaksTiesByRoleIgnoringCase() async throws {
    let db = try makeDatabase()
    _ = try await db.create(Application(company: "acme", roleTitle: "Zeta"))
    _ = try await db.create(Application(company: "Acme", roleTitle: "alpha"))
    _ = try await db.create(Application(company: "Beta", roleTitle: "A"))
    let order = try await db.list(ApplicationFilter(sort: .company)).map(\.roleTitle)
    XCTAssertEqual(order, ["alpha", "Zeta", "A"])
  }

  func testLocationSortIsCaseInsensitiveThenCompany() async throws {
    let db = try makeDatabase()
    _ = try await db.create(Application(company: "B", roleTitle: "R", location: "pune"))
    _ = try await db.create(Application(company: "A", roleTitle: "R", location: "Pune"))
    _ = try await db.create(Application(company: "C", roleTitle: "R", location: "Delhi"))
    let order = try await db.list(ApplicationFilter(sort: .location)).map(\.company)
    XCTAssertEqual(order, ["C", "A", "B"])
  }

  func testVisibilityShowsActiveInactiveOrAll() async throws {
    let db = try makeDatabase()
    _ = try await db.create(Application(company: "Open", roleTitle: "R"))
    let gone = try await db.create(Application(company: "Gone", roleTitle: "R"))
    try await db.setInactive(id: gone.id!, inactive: true)
    let active = try await db.list(ApplicationFilter(visibility: .active)).map(\.company)
    let inactive = try await db.list(ApplicationFilter(visibility: .inactive)).map(\.company)
    let all = try await db.list(ApplicationFilter(visibility: .all, sort: .company)).map(\.company)
    XCTAssertEqual(active, ["Open"])
    XCTAssertEqual(inactive, ["Gone"])
    XCTAssertEqual(all, ["Gone", "Open"])
  }
}

final class AttachmentEventTests: XCTestCase {
  private func image(_ path: String, _ name: String) -> ApplicationImage {
    ApplicationImage(
      id: 0, applicationID: 0, storedPath: path, originalFilename: name, contentType: "image/png",
      sizeBytes: 10, caption: nil, sha256: "abc", createdAt: Timestamp.now(), inactiveAt: nil)
  }

  func testCreateWithSeveralAttachmentsWritesEveryRowAndEventTogether() async throws {
    let db = try makeDatabase()
    let saved = try await db.create(
      Application(company: "A", roleTitle: "R"),
      attachments: [image("captures/1.png", "one.png"), image("captures/2.png", "two.png")])
    let images = try await db.images(for: saved.id!)
    XCTAssertEqual(images.map(\.originalFilename), ["one.png", "two.png"])
    let events = try await db.events(for: saved.id!)
    XCTAssertEqual(Set(events.map(\.eventType)), ["created", "image_added"])
    XCTAssertEqual(events.filter { $0.eventType == "image_added" }.count, 2)
    let added = events.first { $0.eventType == "image_added" && $0.note == "one.png" }
    XCTAssertEqual(added?.metadataJSON, #"{"image_id":\#(images[0].id)}"#)
  }

  func testAFailingAttachmentRollsBackTheWholeCreate() async throws {
    let db = try makeDatabase()
    let same = image("captures/same.png", "x.png")
    do {
      _ = try await db.create(Application(company: "A", roleTitle: "R"), attachments: [same, same])
      XCTFail("expected the duplicate stored path to fail")
    } catch {}
    let all = try await db.list(ApplicationFilter(visibility: .all))
    XCTAssertTrue(all.isEmpty)
  }

  func testImageInactivityIsRecordedOncePerChange() async throws {
    let db = try makeDatabase()
    let record = try await db.create(Application(company: "A", roleTitle: "R"))
    var shot = image("1/a.png", "posting.png")
    shot = ApplicationImage(
      id: 0, applicationID: record.id!, storedPath: shot.storedPath,
      originalFilename: shot.originalFilename, contentType: shot.contentType,
      sizeBytes: shot.sizeBytes, caption: nil, sha256: nil, createdAt: shot.createdAt,
      inactiveAt: nil)
    let stored = try await db.addImage(shot)
    try await db.setImageInactive(id: stored.id, inactive: true)
    try await db.setImageInactive(id: stored.id, inactive: true)
    try await db.setImageInactive(id: stored.id, inactive: false)
    try await db.setImageInactive(id: stored.id, inactive: false)
    let events = try await db.events(for: record.id!)
    let imageEvents = events.filter { $0.eventType.hasPrefix("image_") }
    XCTAssertEqual(
      Set(imageEvents.map(\.eventType)), ["image_added", "image_deactivated", "image_reactivated"])
    XCTAssertEqual(imageEvents.count, 3, "repeating a state writes nothing")
    for event in imageEvents {
      XCTAssertEqual(event.note, "posting.png")
      XCTAssertEqual(event.metadataJSON, #"{"image_id":\#(stored.id)}"#)
    }
    let parent = try await db.application(id: record.id!)
    XCTAssertNil(parent?.inactiveAt, "the application itself is untouched")
  }

  func testMissingScreenshotIsReported() async throws {
    let db = try makeDatabase()
    do {
      try await db.setImageInactive(id: 999, inactive: true)
      XCTFail("expected notFound")
    } catch DatabaseError.notFound {}
  }

  func testAppWrittenEventsHaveReadableLabels() {
    XCTAssertEqual(ActivityType.label(for: "image_deactivated"), "Screenshot deactivated")
    XCTAssertEqual(ActivityType.label(for: "image_added"), "Screenshot added")
    XCTAssertEqual(ActivityType.label(for: "status_changed"), "Status changed")
    XCTAssertEqual(ActivityType.label(for: "resume_sent"), "Resume Sent", "legacy types still read")
    let manual = Set(ActivityType.allCases.map(\.rawValue))
    XCTAssertTrue(manual.isDisjoint(with: ActivityType.appWrittenLabels.keys))
  }
}

final class MenuBarTextTests: XCTestCase {
  func testTitleAndStatsLine() {
    var metrics = DashboardMetrics()
    metrics.applied = 148
    metrics.active = 26
    metrics.weeklySubmitted = 3
    metrics.weeklyTarget = 25
    metrics.interviewing = 2
    XCTAssertEqual(MenuBarText.title(metrics), "148 Applied")
    XCTAssertEqual(
      MenuBarText.statsLine(metrics), "26 active · 3/25 this week · 2 interviewing",
      "same wording as the browser popup")
  }
}

final class CaptureDraftAutosaveTests: XCTestCase {
  func testAutosaveFlagIsParsedAndOffByDefault() throws {
    XCTAssertTrue(try XCTUnwrap(CaptureDraft(url: URL(string: "jobhunter://quick-add?autosave=1")!)).autosave)
    XCTAssertTrue(
      try XCTUnwrap(CaptureDraft(url: URL(string: "jobhunter://quick-add?autosave=true")!)).autosave)
    XCTAssertFalse(try XCTUnwrap(CaptureDraft(url: URL(string: "jobhunter://quick-add?company=A")!)).autosave)
    XCTAssertFalse(
      try XCTUnwrap(CaptureDraft(url: URL(string: "jobhunter://quick-add?autosave=0")!)).autosave)
    XCTAssertNil(
      try XCTUnwrap(CaptureDraft(url: URL(string: "jobhunter://quick-add?notice=hi")!)).notice,
      "a notice never comes from the link")
  }

  func testApplicationIsAppliedTodayWithTheChosenOrInferredSource() throws {
    var draft = CaptureDraft()
    draft.company = " Acme "
    draft.role = "Dev"
    draft.url = "https://boards.greenhouse.io/acme/1"
    let inferred = try XCTUnwrap(draft.application(today: "2026-10-27"))
    XCTAssertEqual(inferred.company, "Acme")
    XCTAssertEqual(inferred.status, .applied)
    XCTAssertEqual(inferred.appliedDate, "2026-10-27")
    XCTAssertEqual(inferred.source, .companyPortal)
    XCTAssertEqual(inferred.workMode, .unknown)
    draft.source = .referral
    draft.workMode = .remote
    let chosen = try XCTUnwrap(draft.application(today: "2026-10-27"))
    XCTAssertEqual(chosen.source, .referral)
    XCTAssertEqual(chosen.workMode, .remote)
    draft.role = "  "
    XCTAssertNil(draft.application())
  }
}

final class ActiveBrowserTabTests: XCTestCase {
  private let safari = ActiveBrowserTabReader.browser(bundleID: "com.apple.Safari")!
  private let arc = ActiveBrowserTabReader.browser(bundleID: "company.thebrowser.Browser")!

  func testScriptsAddressTheBrowserByBundleID() {
    let safariScript = ActiveBrowserTabReader.script(for: safari)
    XCTAssertTrue(safariScript.contains(#"tell application id "com.apple.Safari""#))
    XCTAssertTrue(safariScript.contains("current tab of front window"))
    XCTAssertTrue(safariScript.contains("(name of theTab)"))
    XCTAssertTrue(safariScript.hasPrefix("with timeout of 5 seconds"))
    XCTAssertTrue(safariScript.hasSuffix("end timeout"))
    let arcScript = ActiveBrowserTabReader.script(for: arc)
    XCTAssertTrue(arcScript.contains(#"tell application id "company.thebrowser.Browser""#))
    XCTAssertTrue(arcScript.contains("active tab of front window"))
    XCTAssertTrue(arcScript.contains("(title of theTab)"))
  }

  func testEveryLegacyBrowserIsSupported() {
    XCTAssertEqual(
      Set(ActiveBrowserTabReader.supported.map(\.bundleID)),
      [
        "com.apple.Safari", "com.google.Chrome", "com.google.Chrome.canary",
        "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser.Browser",
      ])
  }

  func testParse() {
    XCTAssertEqual(
      ActiveBrowserTabReader.parse("Engineer at Acme\nhttps://acme.test/jobs/1"),
      ActiveBrowserTab(title: "Engineer at Acme", url: "https://acme.test/jobs/1"))
    XCTAssertEqual(
      ActiveBrowserTabReader.parse("missing value\nhttps://a.test"),
      ActiveBrowserTab(title: "", url: "https://a.test"))
    XCTAssertNil(ActiveBrowserTabReader.parse("Only a title"))
    XCTAssertNil(ActiveBrowserTabReader.parse("Title\nmissing value"))
  }

  func testErrorsMapToMessagesTheUserCanActOn() {
    XCTAssertEqual(
      ActiveBrowserTabReader.failure(errorNumber: -1743, browser: "Safari"), .notPermitted("Safari"))
    XCTAssertTrue(ActiveBrowserTabReader.failure(errorNumber: -1743, browser: "Safari").needsPermission)
    let slow = ActiveBrowserTabReader.failure(errorNumber: -1712, browser: "Arc")
    XCTAssertTrue(slow.message.contains("did not answer within 5 seconds"))
    XCTAssertEqual(
      ActiveBrowserTabReader.failure(errorNumber: -1728, browser: "Arc"), .noWindow("Arc"))
    XCTAssertFalse(ActiveBrowserTabReader.failure(errorNumber: -1, browser: "Arc").needsPermission)
  }

  func testFillIgnoresATabThatIsNotAWebPage() {
    for address in ["file:///Users/me/cv.pdf", "about:blank", "javascript:alert(1)"] {
      let tab = ActiveBrowserTab(title: "Engineer at Acme", url: address)
      let filled = ActiveBrowserTabReader.fill(company: "", role: "", url: "", from: tab)
      XCTAssertEqual(filled.url, "", address)
      XCTAssertEqual(filled.company, "Acme", "the title is still used")
    }
  }

  func testFillOnlyChangesEmptyFields() {
    let tab = ActiveBrowserTab(title: "Engineer at Acme", url: "https://acme.test/1")
    let empty = ActiveBrowserTabReader.fill(company: "", role: " ", url: "", from: tab)
    XCTAssertEqual(empty.company, "Acme")
    XCTAssertEqual(empty.role, "Engineer")
    XCTAssertEqual(empty.url, "https://acme.test/1")
    let typed = ActiveBrowserTabReader.fill(
      company: "Mine", role: "Typed", url: "https://kept.test", from: tab)
    XCTAssertEqual(typed.company, "Mine")
    XCTAssertEqual(typed.role, "Typed")
    XCTAssertEqual(typed.url, "https://kept.test")
  }
}

@MainActor
final class GlobalShortcutTests: XCTestCase {
  func testRegisteringAgainNeverInstallsASecondHandler() {
    let shortcut = GlobalShortcut()
    defer { shortcut.unregister() }
    // An unusual combination, so the test never takes ⌘⇧J from a running JobHunter.
    let key = UInt32(0x50)  // F19
    shortcut.register(keyCode: key, modifiers: 0) {}
    shortcut.register(keyCode: key, modifiers: 0) {}
    shortcut.register(keyCode: key, modifiers: 0) {}
    XCTAssertLessThanOrEqual(shortcut.handlerInstallCount, 1)
  }
}

final class BrowserFamilyInstallerTests: XCTestCase {
  private let chromeID = String(repeating: "a", count: 32)

  func testChromiumBrowsersUseChromeManifestsInTheirOwnFolders() throws {
    let home = try makeTempDirectory()
    let expected: [BrowserHostInstaller.Browser: String] = [
      .chrome: "Google/Chrome/NativeMessagingHosts",
      .chromeCanary: "Google/Chrome Canary/NativeMessagingHosts",
      .chromium: "Chromium/NativeMessagingHosts",
      .edge: "Microsoft Edge/NativeMessagingHosts",
      .brave: "BraveSoftware/Brave-Browser/NativeMessagingHosts",
      .arc: "Arc/User Data/NativeMessagingHosts",
      .vivaldi: "Vivaldi/NativeMessagingHosts",
    ]
    for (browser, suffix) in expected {
      XCTAssertTrue(browser.usesChromeManifest)
      XCTAssertTrue(browser.manifestDirectory(home: home).path.hasSuffix(suffix), "\(browser)")
      let data = try BrowserHostInstaller.manifest(
        hostPath: "/x/host", browser: browser, extensionID: chromeID)
      let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
      XCTAssertEqual(object?["allowed_origins"] as? [String], ["chrome-extension://\(chromeID)/"])
    }
    XCTAssertFalse(BrowserHostInstaller.Browser.firefox.usesChromeManifest)
  }

  func testFirefoxManifestAlsoGoesToZensFolderWhenZenIsPresent() throws {
    let home = try makeTempDirectory()
    let host = home.appendingPathComponent("host")
    let support = home.appendingPathComponent("Library/Application Support")
    let firstOnly = BrowserHostInstaller.Browser.firefox.manifestDirectories(home: home)
    XCTAssertEqual(firstOnly.count, 1, "no Zen folder, no Zen manifest")
    try FileManager.default.createDirectory(
      at: support.appendingPathComponent("zen"), withIntermediateDirectories: true)
    try BrowserHostInstaller.install(
      browser: .firefox, extensionID: BrowserHostInstaller.defaultFirefoxExtensionID,
      hostPath: host, home: home)
    for folder in ["Mozilla", "zen"] {
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath: support.appendingPathComponent(
            "\(folder)/NativeMessagingHosts/com.jobhunter.native.json"
          ).path), folder)
    }
  }

  func testInstallForTheChromiumFamilyOnlyTouchesBrowsersThatWereRun() throws {
    let home = try makeTempDirectory()
    let host = home.appendingPathComponent("host")
    XCTAssertThrowsError(
      try BrowserHostInstaller.installForChromiumFamily(
        extensionID: chromeID, hostPath: host, home: home)
    ) { XCTAssertEqual($0 as? BrowserHostInstaller.InstallError, .noChromiumBrowser) }
    let support = home.appendingPathComponent("Library/Application Support")
    for folder in ["Microsoft Edge", "BraveSoftware/Brave-Browser"] {
      try FileManager.default.createDirectory(
        at: support.appendingPathComponent(folder), withIntermediateDirectories: true)
    }
    let installed = try BrowserHostInstaller.installForChromiumFamily(
      extensionID: chromeID, hostPath: host, home: home)
    XCTAssertEqual(installed, [.edge, .brave])
    XCTAssertNotNil(BrowserHostInstaller.installedManifest(for: .edge, home: home))
    XCTAssertNil(BrowserHostInstaller.installedManifest(for: .chrome, home: home))
  }

  /// JA-11: a manifest whose helper is gone is not reported as a working install.
  func testAManifestPointingAtAMissingHelperIsReportedAsSuch() throws {
    let home = try makeTempDirectory()
    let host = home.appendingPathComponent("host")
    let firefox = BrowserHostInstaller.defaultFirefoxExtensionID
    XCTAssertEqual(BrowserHostInstaller.installState(for: .firefox, home: home), .notInstalled)
    try BrowserHostInstaller.install(
      browser: .firefox, extensionID: firefox, hostPath: host, home: home)
    XCTAssertEqual(BrowserHostInstaller.installState(for: .firefox, home: home), .helperMissing)

    try Data("#!/bin/sh\n".utf8).write(to: host)
    XCTAssertEqual(
      BrowserHostInstaller.installState(for: .firefox, home: home), .helperMissing,
      "a file that cannot run is no helper")
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: host.path)
    XCTAssertEqual(BrowserHostInstaller.installState(for: .firefox, home: home), .installed)
  }
}

final class LegacyImportSuggestionTests: XCTestCase {
  func testSuggestedDatabasePrefersTheEnvironmentThenTheMaintainedCheckout() throws {
    let home = try makeTempDirectory()
    XCTAssertNil(LegacyMigrationService.suggestedDatabase(environment: [:], home: home))
    let maintained = home.appendingPathComponent("Codes/_maintained/job-hunter/db/job_tracker.db")
    try FileManager.default.createDirectory(
      at: maintained.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: maintained)
    XCTAssertEqual(
      LegacyMigrationService.suggestedDatabase(environment: [:], home: home), maintained)
    let custom = home.appendingPathComponent("elsewhere.db")
    try Data().write(to: custom)
    XCTAssertEqual(
      LegacyMigrationService.suggestedDatabase(
        environment: ["JOBHUNTER_LEGACY_DB": custom.path], home: home), custom)
  }

  func testDatabaseInAChosenCheckoutFolder() throws {
    let checkout = try makeTempDirectory()
    XCTAssertNil(LegacyMigrationService.database(in: checkout))
    let file = checkout.appendingPathComponent("db/job_tracker.db")
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: file)
    XCTAssertEqual(LegacyMigrationService.database(in: checkout), file)
    XCTAssertEqual(
      LegacyMigrationService.database(in: file.deletingLastPathComponent()),
      file.deletingLastPathComponent().appendingPathComponent("job_tracker.db"))
    XCTAssertEqual(LegacyMigrationService.database(in: file), file)
  }
}

final class AppliedDateOnStatusChangeTests: XCTestCase {
  private var today: String { IndiaTime.today() }

  func testMovingPastSavedFillsABlankAppliedDateEverywhere() async throws {
    let db = try makeDatabase()
    let edited = try await db.create(Application(company: "Edit", roleTitle: "R"))
    let quick = try await db.create(Application(company: "Quick", roleTitle: "R"))
    let bulk = try await db.create(Application(company: "Bulk", roleTitle: "R"))

    var change = edited
    change.status = .applied
    let value1 = try await db.update(change)
    XCTAssertEqual(value1.appliedDate, today)
    let value2 = try await db.setStatus(id: quick.id!, status: .hrScreen)
    XCTAssertEqual(value2.appliedDate, today)
    try await db.bulkUpdate(ids: [bulk.id!], status: .applied)
    let value3 = try await db.application(id: bulk.id!)
    XCTAssertEqual(value3?.appliedDate, today)
  }

  func testAnExistingDateIsKeptAndSavedLeavesItBlank() async throws {
    let db = try makeDatabase()
    let dated = try await db.create(
      Application(company: "Dated", roleTitle: "R", status: .applied, appliedDate: "2026-01-05"))
    let value4 = try await db.setStatus(id: dated.id!, status: .rejected)
    XCTAssertEqual(value4.appliedDate, "2026-01-05")
    try await db.bulkUpdate(ids: [dated.id!], status: .offer)
    let value5 = try await db.application(id: dated.id!)
    XCTAssertEqual(value5?.appliedDate, "2026-01-05")

    let saved = try await db.create(Application(company: "Saved", roleTitle: "R", status: .applied))
    let value6 = try await db.setStatus(id: saved.id!, status: .saved)
    XCTAssertNil(value6.appliedDate)
    let other = try await db.create(Application(company: "Other", roleTitle: "R"))
    try await db.bulkUpdate(ids: [other.id!], source: .linkedin)  // no status change
    let value7 = try await db.application(id: other.id!)
    XCTAssertNil(value7?.appliedDate)
  }
}

/// Parity cases P10 and P11 of the Fable plan, matching `web/app/queries.py`.
final class UpdatedAtParityTests: XCTestCase {
  private let old = "2020-01-01T00:00:00+05:30"

  private func setUpdated(_ db: AppDatabase, _ id: Int64?) async throws {
    let path = await db.path
    try SQLiteDatabase(path: path).run(
      "UPDATE applications SET updated_at=? WHERE id=?", [old, id])
  }

  /// P10: a bulk edit leaves a row that already holds the chosen values alone.
  func testBulkEditSkipsARowThatAlreadyHasTheValues() async throws {
    let db = try makeDatabase()
    let same = try await db.create(
      Application(company: "Same", roleTitle: "R", source: .linkedin, status: .applied))
    let other = try await db.create(Application(company: "Other", roleTitle: "R"))
    try await setUpdated(db, same.id)
    try await setUpdated(db, other.id)

    try await db.bulkUpdate(ids: [same.id!, other.id!], status: .applied, source: .linkedin)
    let unchanged = try await db.application(id: same.id!)
    XCTAssertEqual(unchanged?.updatedAt, old)
    XCTAssertEqual(unchanged?.revision, same.revision)
    let events = try await db.events(for: same.id!)
    XCTAssertEqual(events.map(\.eventType), ["applied"])
    let changed = try await db.application(id: other.id!)
    XCTAssertNotEqual(changed?.updatedAt, old)
    XCTAssertEqual(changed?.revision, other.revision + 1)
    XCTAssertEqual(changed?.status, .applied)

    // One chosen field that differs is enough for the row to change.
    try await db.bulkUpdate(ids: [same.id!], status: .applied, source: .indeed)
    let moved = try await db.application(id: same.id!)
    XCTAssertEqual(moved?.source, .indeed)
    XCTAssertEqual(moved?.revision, same.revision + 1)
  }

  /// P11: adding, deactivating or reactivating a screenshot changes `updated_at`, not `revision`.
  func testScreenshotChangesTouchUpdatedAtOnly() async throws {
    let db = try makeDatabase()
    let record = try await db.create(Application(company: "A", roleTitle: "R"))
    let shot = ApplicationImage(
      id: 0, applicationID: record.id!, storedPath: "1/a.png", originalFilename: "a.png",
      contentType: "image/png", sizeBytes: 10, caption: nil, sha256: nil,
      createdAt: Timestamp.now(), inactiveAt: nil)

    try await setUpdated(db, record.id)
    let stored = try await db.addImage(shot)
    var after = try await db.application(id: record.id!)
    XCTAssertNotEqual(after?.updatedAt, old, "adding")
    XCTAssertEqual(after?.revision, record.revision)

    try await setUpdated(db, record.id)
    try await db.setImageInactive(id: stored.id, inactive: true)
    after = try await db.application(id: record.id!)
    XCTAssertNotEqual(after?.updatedAt, old, "deactivating")
    XCTAssertEqual(after?.revision, record.revision)

    try await setUpdated(db, record.id)
    try await db.setImageInactive(id: stored.id, inactive: false)
    after = try await db.application(id: record.id!)
    XCTAssertNotEqual(after?.updatedAt, old, "reactivating")
    XCTAssertEqual(after?.revision, record.revision)

    // Repeating a state changes nothing, so it touches nothing either.
    try await setUpdated(db, record.id)
    try await db.setImageInactive(id: stored.id, inactive: false)
    after = try await db.application(id: record.id!)
    XCTAssertEqual(after?.updatedAt, old)
  }
}

/// Parity case P2 (decision 5): logging "Rejected", "Withdrawn" or "Offer received" sets the status,
/// as `web/app/routes/applications.py` does.
@MainActor
final class LogActivitySetsStatusTests: XCTestCase {
  func testTheThreeOutcomesSetTheStatusOnceAndKeepTheNote() async throws {
    let paths = AppPaths(root: try makeTempDirectory().appendingPathComponent("JobHunter"))
    let state = makeAppState(paths: paths)
    let db = try XCTUnwrap(state.database)
    let cases: [(ActivityType, ApplicationStatus, String)] = [
      (.rejected, .rejected, "rejected"), (.withdrawn, .withdrawn, "withdrawn"),
      (.offerReceived, .offer, "offer_received"),
    ]
    for (type, status, eventType) in cases {
      let record = try await db.create(Application(company: "Co \(status)", roleTitle: "R"))
      let failure = await state.addEvent(record, type: type.rawValue, note: "Called today")
      XCTAssertNil(failure)
      let stored = try await db.application(id: record.id!)
      XCTAssertEqual(stored?.status, status)
      XCTAssertEqual(stored?.appliedDate, IndiaTime.today(), "a blank applied date is filled")
      let events = try await db.events(for: record.id!)
      XCTAssertEqual(events.filter { $0.eventType == eventType }.count, 1, "\(type)")
      XCTAssertEqual(events.first { $0.eventType == eventType }?.note, nil)
      let notes = events.filter { $0.eventType == "note_added" }
      XCTAssertEqual(notes.map(\.note), ["Called today"])
    }
  }

  func testWithoutANoteNoNoteIsAddedAndOtherTypesAreRecordedAsTheyAre() async throws {
    let paths = AppPaths(root: try makeTempDirectory().appendingPathComponent("JobHunter"))
    let state = makeAppState(paths: paths)
    let db = try XCTUnwrap(state.database)
    let record = try await db.create(
      Application(company: "A", roleTitle: "R", status: .applied, appliedDate: "2026-01-05"))
    _ = await state.addEvent(record, type: ActivityType.rejected.rawValue, note: nil)
    _ = await state.addEvent(record, type: ActivityType.followUpSent.rawValue, note: "Sent")
    let stored = try await db.application(id: record.id!)
    XCTAssertEqual(stored?.status, .rejected)
    XCTAssertEqual(stored?.appliedDate, "2026-01-05")
    let events = try await db.events(for: record.id!)
    XCTAssertEqual(events.map(\.eventType).sorted(), ["applied", "follow_up_sent", "rejected"])
  }
}
