import AppKit

/// The title and address of a browser's current tab.
struct ActiveBrowserTab: Equatable {
  let title: String
  let url: String
}

/// Reads the current tab of a supported browser through Apple Events, for Quick Add's "Use Active Tab".
/// macOS asks the user once per browser (Privacy & Security → Automation); without that permission,
/// the user types the details instead.
enum ActiveBrowserTabReader {
  struct Browser: Equatable, Identifiable {
    let bundleID: String
    let name: String
    /// Safari names the tab's title `name` and its tab `current tab`; Chromium browsers say `title`
    /// and `active tab`.
    let isSafari: Bool
    var id: String { bundleID }
  }

  enum Failure: Error, Equatable {
    case noSupportedBrowser
    case noWindow(String)
    case notPermitted(String)
    case failed(String, String)

    var message: String {
      switch self {
      case .noSupportedBrowser:
        "Open the job posting in Safari, Chrome, Edge, Brave or Arc, then try again."
      case .noWindow(let browser): "\(browser) has no open window."
      case .notPermitted(let browser):
        "JobHunter isn't allowed to read \(browser)'s current tab. Allow it in System Settings → "
          + "Privacy & Security → Automation, or type the details."
      case .failed(let browser, let detail): "Could not read \(browser)'s current tab. \(detail)"
      }
    }

    var needsPermission: Bool {
      if case .notPermitted = self { return true }
      return false
    }
  }

  static let supported: [Browser] = [
    Browser(bundleID: "com.apple.Safari", name: "Safari", isSafari: true),
    Browser(bundleID: "com.google.Chrome", name: "Chrome", isSafari: false),
    Browser(bundleID: "com.google.Chrome.canary", name: "Chrome Canary", isSafari: false),
    Browser(bundleID: "com.microsoft.edgemac", name: "Edge", isSafari: false),
    Browser(bundleID: "com.brave.Browser", name: "Brave", isSafari: false),
    Browser(bundleID: "company.thebrowser.Browser", name: "Arc", isSafari: false),
  ]

  static let automationSettingsURL = URL(
    string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!

  static func browser(bundleID: String?) -> Browser? {
    supported.first { $0.bundleID == bundleID }
  }

  /// The bundle id of the frontmost app when it is a supported browser.
  @MainActor static func frontmostSupportedBrowser() -> String? {
    browser(bundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)?.bundleID
  }

  /// Supported browsers that are running now, in the order of `supported`.
  @MainActor static func runningBrowsers() -> [Browser] {
    let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    return supported.filter { running.contains($0.bundleID) }
  }

  /// The browser "Use Active Tab" reads by default: the one that was in front when Quick Add opened if
  /// it is still running, otherwise the only running supported browser.
  @MainActor static func preferredBrowser(lastFrontmost: String?) -> Browser? {
    let running = runningBrowsers()
    if let last = running.first(where: { $0.bundleID == lastFrontmost }) { return last }
    return running.count == 1 ? running[0] : nil
  }

  /// AppleScript that returns the tab's title and URL on two lines. Addressed by bundle id, so the
  /// browser's display name or language does not matter. It runs on the main thread (NSAppleScript is not
  /// safe elsewhere), so a short timeout bounds how long a hung browser can freeze the form; the
  /// default would be two minutes.
  static func script(for browser: Browser) -> String {
    let tab = browser.isSafari ? "current tab" : "active tab"
    let title = browser.isSafari ? "name" : "title"
    return """
      with timeout of \(timeoutSeconds) seconds
        tell application id "\(browser.bundleID)"
          if (count of windows) is 0 then error number -1728
          set theTab to \(tab) of front window
          return (\(title) of theTab) & linefeed & (URL of theTab)
        end tell
      end timeout
      """
  }

  static let timeoutSeconds = 5

  /// The tab from the script's output; `nil` when there is no address.
  static func parse(_ output: String) -> ActiveBrowserTab? {
    let lines = output.components(separatedBy: .newlines)
    guard lines.count >= 2 else { return nil }
    let url = lines[lines.count - 1].trimmingCharacters(in: .whitespaces)
    let title = lines.dropLast().joined(separator: " ").trimmingCharacters(in: .whitespaces)
    guard !url.isEmpty, url != "missing value" else { return nil }
    return ActiveBrowserTab(title: title == "missing value" ? "" : title, url: url)
  }

  static func failure(errorNumber: Int, browser: String, detail: String = "") -> Failure {
    switch errorNumber {
    case -1743, -1744: .notPermitted(browser)
    case -1728, -1719: .noWindow(browser)
    // The timeout also runs while macOS shows the first-time permission prompt.
    case -1712:
      .failed(
        browser,
        "\(browser) did not answer within \(timeoutSeconds) seconds. If macOS just asked for permission, try again.")
    default: .failed(browser, detail)
    }
  }

  /// Runs on the main thread: Apple Events may show the system's permission prompt.
  @MainActor static func read(_ browser: Browser) -> Result<ActiveBrowserTab, Failure> {
    guard let script = NSAppleScript(source: script(for: browser)) else {
      return .failure(.failed(browser.name, "The script could not be prepared."))
    }
    var error: NSDictionary?
    let result = script.executeAndReturnError(&error)
    if let error {
      let number = error[NSAppleScript.errorNumber] as? Int ?? 0
      let detail = error[NSAppleScript.errorMessage] as? String ?? ""
      return .failure(failure(errorNumber: number, browser: browser.name, detail: detail))
    }
    guard let tab = parse(result.stringValue ?? "") else {
      return .failure(.failed(browser.name, "The current tab has no address."))
    }
    return .success(tab)
  }

  /// Fills the URL, role and company from the tab, but only fields that are still empty, so nothing the
  /// user typed is replaced. The title is split like the browser extension does: "Role at Company".
  static func fill(
    company: String, role: String, url: String, from tab: ActiveBrowserTab
  ) -> (company: String, role: String, url: String) {
    func blank(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespaces).isEmpty }
    let split = ApplicationJSON.splitTitle(tab.title)
    return (
      blank(company) ? (split.company ?? company) : company,
      blank(role) ? (split.role ?? role) : role,
      // A file:, about: or javascript: tab is not a job posting; leave the field for the user.
      blank(url) && CaptureDraft.isWebURL(tab.url) ? tab.url : url
    )
  }
}
