import XCTest

@testable import JobHunter

final class CaptureDraftTests: XCTestCase {
  private func draft(_ query: String) -> CaptureDraft? {
    CaptureDraft(url: URL(string: "jobhunter://quick-add?\(query)")!)
  }

  func testOnlyTheQuickAddLinkIsAccepted() {
    XCTAssertNil(CaptureDraft(url: URL(string: "https://example.com")!))
    XCTAssertNil(CaptureDraft(url: URL(string: "jobhunter://delete-everything")!))
    XCTAssertNil(CaptureDraft(url: URL(string: "otherapp://quick-add?company=A")!))
    XCTAssertNotNil(draft("company=A"))
  }

  func testNonWebLinksAreDroppedNotCarriedIntoTheForm() {
    for bad in ["javascript:alert(1)", "file:///etc/passwd", "ftp://x.test/a", "not a url", ""] {
      let encoded = bad.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
      XCTAssertEqual(draft("url=\(encoded)")?.url, "", bad)
    }
    XCTAssertEqual(draft("url=HTTPS%3A%2F%2FAcme.test%2Fjob")?.url, "HTTPS://Acme.test/job")
  }

  func testFieldsAreCappedAndControlCharactersRemoved() {
    let long = String(repeating: "a", count: 5000)
    let parsed = draft("company=\(long)&role=Dev%00%07Ops&notes=line1%0Aline2")
    XCTAssertEqual(parsed?.company.count, 200)
    XCTAssertEqual(parsed?.role, "DevOps")
    XCTAssertEqual(parsed?.notes, "line1\nline2", "notes keep their line breaks")
    XCTAssertEqual(draft("company=a%0Ab")?.company, "ab", "single-line fields drop line breaks")
  }

  func testSourceAndWorkModeAreParsedOnlyWhenRecognised() {
    let known = draft("source=LinkedIn&work_mode=Remote")
    XCTAssertEqual(known?.source, .linkedin)
    XCTAssertEqual(known?.workMode, .remote)
    let unknown = draft("source=carrier-pigeon&work_mode=moon")
    XCTAssertNil(unknown?.source)
    XCTAssertNil(unknown?.workMode)
  }

  func testMissingFieldsBecomeEmptyStrings() {
    let parsed = draft("company=Acme")
    XCTAssertEqual(parsed?.role, "")
    XCTAssertEqual(parsed?.url, "")
    XCTAssertEqual(parsed?.notes, "")
  }
}

final class BrowserHostInstallerTests: XCTestCase {
  private func decode(_ data: Data) throws -> [String: Any] {
    try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  func testFirefoxManifestListsAllowedExtensions() throws {
    let json = try decode(
      BrowserHostInstaller.manifest(
        hostPath: "/Applications/JobHunter.app/Contents/MacOS/NativeMessagingHost",
        browser: .firefox, extensionID: "job-tracker-quick-add@local"))
    XCTAssertEqual(json["name"] as? String, "com.jobhunter.native")
    XCTAssertEqual(json["type"] as? String, "stdio")
    XCTAssertEqual(
      json["path"] as? String, "/Applications/JobHunter.app/Contents/MacOS/NativeMessagingHost")
    XCTAssertEqual(json["allowed_extensions"] as? [String], ["job-tracker-quick-add@local"])
    XCTAssertNil(json["allowed_origins"])
  }

  func testChromeManifestUsesAnOriginAndRejectsBadIDs() throws {
    let id = String(repeating: "a", count: 32)
    let json = try decode(
      BrowserHostInstaller.manifest(hostPath: "/x/host", browser: .chrome, extensionID: id))
    XCTAssertEqual(json["allowed_origins"] as? [String], ["chrome-extension://\(id)/"])
    for bad in [
      "", "short", String(repeating: "z", count: 32), id + "a", "UPPER" + id.dropFirst(5),
    ] {
      XCTAssertThrowsError(
        try BrowserHostInstaller.manifest(hostPath: "/x", browser: .chrome, extensionID: bad), bad)
    }
  }

  func testFirefoxIDValidationRejectsJSONBreakingCharacters() {
    XCTAssertTrue(BrowserHostInstaller.isValid(extensionID: "a@b.c", for: .firefox))
    XCTAssertTrue(
      BrowserHostInstaller.isValid(
        extensionID: "{12345678-aaaa-bbbb-cccc-1234567890ab}", for: .firefox))
    XCTAssertFalse(
      BrowserHostInstaller.isValid(extensionID: "x\"],\"path\":\"/evil", for: .firefox))
    XCTAssertFalse(BrowserHostInstaller.isValid(extensionID: "", for: .firefox))
  }

  func testInstallWritesTheManifestUnderTheBrowsersDirectory() throws {
    let home = try makeTempDirectory()
    let host = home.appendingPathComponent("NativeMessagingHost")
    FileManager.default.createFile(atPath: host.path, contents: Data("#!/bin/sh".utf8))
    let file = try BrowserHostInstaller.install(
      browser: .firefox, extensionID: "job-tracker-quick-add@local", hostPath: host, home: home)
    XCTAssertEqual(
      file.path,
      home.appendingPathComponent(
        "Library/Application Support/Mozilla/NativeMessagingHosts/com.jobhunter.native.json"
      ).path)
    XCTAssertNotNil(BrowserHostInstaller.installedManifest(for: .firefox, home: home))
    XCTAssertNil(BrowserHostInstaller.installedManifest(for: .chrome, home: home))
    XCTAssertTrue(
      BrowserHostInstaller.Browser.chrome.manifestDirectory(home: home).path.hasSuffix(
        "Google/Chrome/NativeMessagingHosts"))
  }

  func testInstallWithoutAHelperExplainsWhy() throws {
    XCTAssertThrowsError(
      try BrowserHostInstaller.install(
        browser: .firefox, extensionID: "a@b.c", hostPath: nil, home: try makeTempDirectory())
    ) { XCTAssertEqual($0 as? BrowserHostInstaller.InstallError, .hostMissing) }
  }
}

/// Runs the real helper binary with a crafted stdin, in dry-run mode so no app is launched.
final class NativeHostTests: XCTestCase {
  private struct Reply: Decodable {
    let ok: Bool
    let message: String
    let handoff: String?
    let stats: BrowserStats?
  }

  private func hostURL() throws -> URL {
    let build = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
    let url = build.appendingPathComponent("NativeMessagingHost")
    guard FileManager.default.isExecutableFile(atPath: url.path) else {
      throw XCTSkip("NativeMessagingHost was not built next to the test bundle (\(url.path)).")
    }
    return url
  }

  /// Every run gets its own data folder, so the helper never reads the installed app's
  /// shared preferences or its real autosave token.
  private func run(header: Data, body: Data, home: URL? = nil) throws -> Reply? {
    let process = Process()
    process.executableURL = try hostURL()
    let home = try home ?? makeTempDirectory()
    process.environment = ["JOBHUNTER_HOST_DRY_RUN": "1", "JOBHUNTER_HOME": home.path]
    let input = Pipe()
    let output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    try process.run()
    input.fileHandleForWriting.write(header + body)
    try? input.fileHandleForWriting.close()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard data.count > 4 else { return nil }
    let length = Int(data.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
    return try JSONDecoder().decode(Reply.self, from: data.dropFirst(4).prefix(length))
  }

  private func send(_ json: String, home: URL? = nil) throws -> Reply? {
    let body = Data(json.utf8)
    var length = UInt32(body.count).littleEndian
    return try run(header: Data(bytes: &length, count: 4), body: body, home: home)
  }

  func testStatisticsAreReadFromTheAppsSnapshot() throws {
    let home = try makeTempDirectory()
    var metrics = DashboardMetrics()
    metrics.active = 7
    metrics.weeklySubmitted = 3
    metrics.weeklyTarget = 25
    metrics.interviewing = 2
    BrowserStats.write(metrics, to: AppPaths(root: home))
    let reply = try XCTUnwrap(try send(#"{"type":"stats"}"#, home: home))
    XCTAssertTrue(reply.ok)
    XCTAssertEqual(reply.stats?.active, 7)
    XCTAssertEqual(reply.message, "7 active · 3/25 this week · 2 interviewing")
    XCTAssertNil(reply.handoff, "a stats request never opens the app")
  }

  func testStatisticsBeforeTheAppHasRunExplainWhy() throws {
    let reply = try XCTUnwrap(try send(#"{"type":"stats"}"#, home: try makeTempDirectory()))
    XCTAssertFalse(reply.ok)
    XCTAssertTrue(reply.message.contains("Open JobHunter"))
  }

  func testAValidMessageBecomesAQuickAddLink() throws {
    let reply = try XCTUnwrap(
      try send(
        #"{"url":"https://acme.test/job","company":"Acme","role":"Dev","notes":"hi","source":"linkedin","work_mode":"remote"}"#
      ))
    XCTAssertTrue(reply.ok)
    let handoff = try XCTUnwrap(reply.handoff.flatMap(URL.init(string:)))
    let draft = try XCTUnwrap(
      CaptureDraft(url: handoff), "the app must accept what the helper sends")
    XCTAssertEqual(draft.company, "Acme")
    XCTAssertEqual(draft.role, "Dev")
    XCTAssertEqual(draft.url, "https://acme.test/job")
    XCTAssertEqual(draft.source, .linkedin)
    XCTAssertEqual(draft.workMode, .remote)
  }

  func testAutosaveIsForwardedOnlyWhenAsked() throws {
    let asked = try XCTUnwrap(
      try send(#"{"company":"Acme","role":"Dev","url":"https://a.test/1","autosave":true}"#))
    let saving = try XCTUnwrap(asked.handoff.flatMap(URL.init(string:)).flatMap(CaptureDraft.init))
    XCTAssertTrue(saving.autosave)

    for json in [
      #"{"company":"Acme","role":"Dev","autosave":false}"#, #"{"company":"Acme","role":"Dev"}"#,
    ] {
      let reply = try XCTUnwrap(try send(json))
      XCTAssertFalse(reply.handoff?.contains("autosave") ?? true, json)
      let draft = try XCTUnwrap(reply.handoff.flatMap(URL.init(string:)).flatMap(CaptureDraft.init))
      XCTAssertFalse(draft.autosave)
    }
  }

  func testAutosaveCarriesTheAppsTokenWhenThereIsOne() throws {
    let home = try makeTempDirectory()
    let json = #"{"company":"Acme","role":"Dev","autosave":true}"#
    let before = try XCTUnwrap(try send(json, home: home))
    XCTAssertFalse(before.handoff?.contains("token=") ?? true, "no token before the app has run")

    let token = try XCTUnwrap(AutosaveToken.current(in: home))
    let after = try XCTUnwrap(try send(json, home: home))
    let draft = try XCTUnwrap(after.handoff.flatMap(URL.init(string:)).flatMap(CaptureDraft.init))
    XCTAssertEqual(draft.token, token)
    let review = try XCTUnwrap(try send(#"{"company":"Acme","role":"Dev"}"#, home: home))
    XCTAssertFalse(review.handoff?.contains("token=") ?? true, "only autosave links carry it")
  }

  func testTitleIsUsedWhenThereIsNoRole() throws {
    let reply = try XCTUnwrap(try send(#"{"title":"Staff Engineer","url":"https://a.test/x"}"#))
    XCTAssertEqual(
      reply.handoff.flatMap(URL.init(string:)).flatMap(CaptureDraft.init(url:))?.role,
      "Staff Engineer")
  }

  func testNonWebLinksAreRejected() throws {
    for bad in ["javascript:alert(1)", "file:///etc/passwd", "ftp://x.test/a"] {
      let reply = try XCTUnwrap(try send(#"{"url":"\#(bad)","role":"Dev"}"#), bad)
      XCTAssertFalse(reply.ok, bad)
      XCTAssertNil(reply.handoff)
    }
  }

  func testAnUnparseableLinkCannotSlipThroughTheSchemeCheck() throws {
    let reply = try XCTUnwrap(try send(#"{"url":"javascript:alert(1) x","role":"Dev"}"#))
    XCTAssertFalse(reply.ok)
  }

  func testUppercaseSchemesAreAccepted() throws {
    let reply = try XCTUnwrap(try send(#"{"url":"HTTPS://Acme.test/x","role":"Dev"}"#))
    XCTAssertTrue(reply.ok)
  }

  func testAnOversizedLengthHeaderIsRefusedWithoutReadingForever() throws {
    var length = UInt32(100 * 1024 * 1024).littleEndian
    let reply = try XCTUnwrap(try run(header: Data(bytes: &length, count: 4), body: Data()))
    XCTAssertFalse(reply.ok)
    XCTAssertTrue(reply.message.lowercased().contains("large"))
  }

  func testATruncatedBodyIsRefused() throws {
    var length = UInt32(500).littleEndian
    let reply = try XCTUnwrap(
      try run(header: Data(bytes: &length, count: 4), body: Data("{}".utf8)))
    XCTAssertFalse(reply.ok)
  }

  func testMalformedJSONIsRefused() throws {
    let reply = try XCTUnwrap(try send("{not json"))
    XCTAssertFalse(reply.ok)
  }

  func testLongFieldsAreTruncated() throws {
    let long = String(repeating: "x", count: 10_000)
    let reply = try XCTUnwrap(try send(#"{"company":"\#(long)","role":"Dev"}"#))
    XCTAssertTrue(reply.ok)
    let draft = reply.handoff.flatMap(URL.init(string:)).flatMap(CaptureDraft.init(url:))
    XCTAssertEqual(draft?.company.count, 200)
  }
}
