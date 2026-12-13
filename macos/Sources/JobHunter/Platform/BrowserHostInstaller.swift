import Foundation

/// Writes the browser's native-messaging manifest that points at the helper inside JobHunter.app.
/// This replaces `Packaging/install-browser-host.sh` so it can be done from Settings.
enum BrowserHostInstaller {
  static let hostName = "com.jobhunter.native"
  static let defaultFirefoxExtensionID = "job-tracker-quick-add@local"

  enum Browser: String, CaseIterable, Identifiable {
    case firefox, chrome, chromeCanary, chromium, edge, brave, arc, vivaldi
    var id: String { rawValue }
    var label: String {
      switch self {
      case .firefox: "Firefox / Zen"
      case .chrome: "Chrome"
      case .chromeCanary: "Chrome Canary"
      case .chromium: "Chromium"
      case .edge: "Microsoft Edge"
      case .brave: "Brave"
      case .arc: "Arc"
      case .vivaldi: "Vivaldi"
      }
    }

    /// Chromium-based browsers share Chrome's manifest format and extension ids.
    var usesChromeManifest: Bool { self != .firefox }

    static var chromiumFamily: [Browser] { allCases.filter(\.usesChromeManifest) }

    /// The browser's folders under `~/Library/Application Support`, primary first. Zen is a Firefox fork
    /// with its own `zen` folder next to Firefox's `Mozilla` one.
    var supportFolders: [String] {
      switch self {
      case .firefox: ["Mozilla", "zen"]
      case .chrome: ["Google/Chrome"]
      case .chromeCanary: ["Google/Chrome Canary"]
      case .chromium: ["Chromium"]
      case .edge: ["Microsoft Edge"]
      case .brave: ["BraveSoftware/Brave-Browser"]
      case .arc: ["Arc/User Data"]
      case .vivaldi: ["Vivaldi"]
      }
    }

    private static func support(_ home: URL) -> URL {
      home.appendingPathComponent("Library/Application Support", isDirectory: true)
    }

    /// Where the browser reads manifests from; always the primary folder.
    func manifestDirectory(home: URL) -> URL {
      Self.support(home).appendingPathComponent(supportFolders[0])
        .appendingPathComponent("NativeMessagingHosts")
    }

    /// The primary folder, plus each other folder whose browser data exists on this Mac.
    func manifestDirectories(home: URL) -> [URL] {
      let support = Self.support(home)
      return [manifestDirectory(home: home)]
        + supportFolders.dropFirst()
        .filter { FileManager.default.fileExists(atPath: support.appendingPathComponent($0).path) }
        .map { support.appendingPathComponent($0).appendingPathComponent("NativeMessagingHosts") }
    }

    /// Whether the browser has been run on this Mac, judged by its data folder.
    func isPresent(home: URL) -> Bool {
      supportFolders.contains {
        FileManager.default.fileExists(atPath: Self.support(home).appendingPathComponent($0).path)
      }
    }
  }

  enum InstallError: LocalizedError, Equatable {
    case hostMissing
    case invalidExtensionID(Browser)
    case noChromiumBrowser
    var errorDescription: String? {
      switch self {
      case .hostMissing:
        "The browser helper was not found. Run JobHunter from the installed JobHunter.app, not from a development build."
      case .invalidExtensionID(let browser) where browser.usesChromeManifest:
        "A \(browser.label) extension ID is 32 letters from a to p."
      case .invalidExtensionID:
        "Enter the extension ID from the add-on's manifest, for example job-tracker-quick-add@local."
      case .noChromiumBrowser:
        "No Chromium-based browser was found on this Mac."
      }
    }
  }

  /// The helper executable shipped inside the app bundle, if present.
  static func hostExecutable(bundle: Bundle = .main) -> URL? {
    let url = bundle.bundleURL.appendingPathComponent("Contents/MacOS/NativeMessagingHost")
    return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
  }

  static func isValid(extensionID: String, for browser: Browser) -> Bool {
    if browser.usesChromeManifest {
      return extensionID.range(of: "^[a-p]{32}$", options: .regularExpression) != nil
    }
    return extensionID.range(of: "^[A-Za-z0-9._@{}-]{3,100}$", options: .regularExpression) != nil
  }

  static func manifest(hostPath: String, browser: Browser, extensionID: String) throws -> Data {
    guard isValid(extensionID: extensionID, for: browser) else {
      throw InstallError.invalidExtensionID(browser)
    }
    var object: [String: Any] = [
      "name": hostName,
      "description": "JobHunter native quick capture bridge",
      "path": hostPath,
      "type": "stdio",
    ]
    if browser.usesChromeManifest {
      object["allowed_origins"] = ["chrome-extension://\(extensionID)/"]
    } else {
      object["allowed_extensions"] = [extensionID]
    }
    return try JSONSerialization.data(
      withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
  }

  /// Writes the manifest into every folder the browser reads and returns the primary file.
  @discardableResult
  static func install(
    browser: Browser, extensionID: String, hostPath: URL? = hostExecutable(),
    home: URL = FileManager.default.homeDirectoryForCurrentUser
  ) throws -> URL {
    guard let hostPath else { throw InstallError.hostMissing }
    let data = try manifest(hostPath: hostPath.path, browser: browser, extensionID: extensionID)
    var files = [URL]()
    for directory in browser.manifestDirectories(home: home) {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let file = directory.appendingPathComponent("\(hostName).json")
      try data.write(to: file, options: .atomic)
      files.append(file)
    }
    return files[0]
  }

  /// Installs for every Chromium-based browser that has been run on this Mac, with one extension id
  /// (an unpacked extension gets the same id in each when loaded from the same folder).
  @discardableResult
  static func installForChromiumFamily(
    extensionID: String, hostPath: URL? = hostExecutable(),
    home: URL = FileManager.default.homeDirectoryForCurrentUser
  ) throws -> [Browser] {
    let present = Browser.chromiumFamily.filter { $0.isPresent(home: home) }
    guard !present.isEmpty else { throw InstallError.noChromiumBrowser }
    for browser in present {
      try install(browser: browser, extensionID: extensionID, hostPath: hostPath, home: home)
    }
    return present
  }

  static func installedManifest(
    for browser: Browser, home: URL = FileManager.default.homeDirectoryForCurrentUser
  ) -> URL? {
    let file = browser.manifestDirectory(home: home).appendingPathComponent("\(hostName).json")
    return FileManager.default.fileExists(atPath: file.path) ? file : nil
  }

  enum InstallState: Equatable { case notInstalled, installed, helperMissing }

  /// Whether the browser's manifest is there, and whether the helper its `path` names still is: an
  /// app moved or deleted since leaves a manifest that points at nothing.
  static func installState(
    for browser: Browser, home: URL = FileManager.default.homeDirectoryForCurrentUser
  ) -> InstallState {
    guard let file = installedManifest(for: browser, home: home) else { return .notInstalled }
    var isFolder: ObjCBool = false
    guard let data = try? Data(contentsOf: file),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let path = object["path"] as? String,
      FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), !isFolder.boolValue,
      FileManager.default.isExecutableFile(atPath: path)
    else { return .helperMissing }
    return .installed
  }
}
