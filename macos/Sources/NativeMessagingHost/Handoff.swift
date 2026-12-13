import AppKit
import Foundation

/// What the browser popup sends and what it gets back. Shared by the native-messaging helper (Chrome,
/// Firefox; `main.swift`) and the Safari extension handler, so every browser is answered the same way.
/// Neither touches the database: a capture becomes a `jobhunter://quick-add` link. The app saves it
/// straight away when the popup asked for that (`autosave`) and nothing needs a look; otherwise it opens
/// Quick Add prefilled for the user to save.

struct Message: Decodable {
  /// `"stats"` asks for the dashboard counts; anything else (or nothing) is a capture.
  let type: String?
  let url: String?
  let title: String?
  let company: String?
  let role: String?
  let notes: String?
  let source: String?
  let workMode: String?
  /// Save without opening Quick Add, when the app can.
  let autosave: Bool?
  enum CodingKeys: String, CodingKey {
    case type, url, title, company, role, notes, source, autosave
    case workMode = "work_mode"
  }
}

/// Counts written by the app to `browser-stats.json` after every reload.
struct Stats: Codable {
  let active: Int
  let interviewing: Int
  let total: Int
  let weeklySubmitted: Int
  let weeklyTarget: Int
  let updatedAt: String
}

struct Reply: Encodable {
  let ok: Bool
  let message: String
  /// Only present in dry-run mode, which tests use so no real app is launched.
  let handoff: String?
  var stats: Stats? = nil
}

enum Handoff {
  /// The extension protocol allows up to 1 MiB; a job posting title and link never need more than this.
  static let maxMessageBytes = 64 * 1024

  /// Same order of precedence as the app's `AppPaths.resolve`. Built from the real home folder because
  /// the sandboxed Safari extension would otherwise get its own container's Application Support.
  /// This target cannot import the app, so the suite, key and file names here are copies of
  /// `AppPaths`, `BrowserStats` and `AutosaveToken`; NativeHostTests runs this binary against files the
  /// app's own code wrote, which catches any drift.
  static func dataRoot() -> URL {
    if let override = ProcessInfo.processInfo.environment["JOBHUNTER_HOME"], !override.isEmpty {
      return URL(fileURLWithPath: override, isDirectory: true)
    }
    if let chosen = UserDefaults(suiteName: "com.jobhunter.shared")?.string(
      forKey: "dataFolderPath"), !chosen.isEmpty
    {
      return URL(fileURLWithPath: chosen, isDirectory: true)
    }
    let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
    return URL(fileURLWithPath: home, isDirectory: true)
      .appendingPathComponent("Library/Application Support/JobHunter", isDirectory: true)
  }

  /// The app's secret for links that may save without review (`AutosaveToken` in the app).
  static func autosaveToken() -> String? {
    let file = dataRoot().appendingPathComponent("autosave-token")
    guard let data = try? Data(contentsOf: file),
      let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
      text.count == 64, text.allSatisfy(\.isHexDigit)
    else { return nil }
    return text
  }

  static func clean(_ text: String?, limit: Int, multiline: Bool = false) -> String {
    let scalars = (text ?? "").unicodeScalars.filter { scalar in
      if scalar == "\n" || scalar == "\t" { return multiline }
      return !CharacterSet.controlCharacters.contains(scalar)
    }
    return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
      .prefix(limit).description
  }

  static func isWebURL(_ text: String) -> Bool {
    guard let parsed = URL(string: text), let scheme = parsed.scheme?.lowercased(),
      scheme == "http" || scheme == "https", parsed.host?.isEmpty == false
    else { return false }
    return true
  }

  /// Answers one message: the counts, or a checked hand-off to the app's Quick Add form.
  static func reply(to message: Message, dryRun: Bool) -> Reply {
    if message.type == "stats" { return statistics() }

    let rawURL = clean(message.url, limit: 2048)
    if !rawURL.isEmpty && !isWebURL(rawURL) {
      return Reply(ok: false, message: "Only http and https links are accepted.", handoff: nil)
    }
    var components = URLComponents()
    components.scheme = "jobhunter"
    components.host = "quick-add"
    components.queryItems = [
      URLQueryItem(name: "company", value: clean(message.company, limit: 200)),
      URLQueryItem(name: "role", value: clean(message.role ?? message.title, limit: 300)),
      URLQueryItem(name: "url", value: rawURL),
      URLQueryItem(name: "notes", value: clean(message.notes, limit: 4000, multiline: true)),
      URLQueryItem(name: "source", value: clean(message.source, limit: 40)),
      URLQueryItem(name: "work_mode", value: clean(message.workMode, limit: 40)),
    ]
    let autosave = message.autosave == true
    if autosave {
      components.queryItems?.append(URLQueryItem(name: "autosave", value: "1"))
      // Written by the app; without it (app never opened, or a data folder Safari cannot read) the
      // app opens Quick Add for review instead of saving.
      if let token = autosaveToken() {
        components.queryItems?.append(URLQueryItem(name: "token", value: token))
      }
    }
    guard let handoff = components.url else {
      return Reply(ok: false, message: "The capture could not be prepared.", handoff: nil)
    }
    if dryRun { return Reply(ok: true, message: "Dry run", handoff: handoff.absoluteString) }
    if NSWorkspace.shared.open(handoff) {
      // The helper cannot see the database, so it cannot know whether the save went through; the app
      // confirms with a notification, or opens Quick Add to say why not.
      let message =
        autosave
        ? "Sent to JobHunter. It saves it straight away, or opens Quick Add if something needs a look."
        : "Quick Add opened in JobHunter. Review it there and press Save."
      return Reply(ok: true, message: message, handoff: nil)
    }
    return Reply(
      ok: false, message: "JobHunter could not be opened. Is it installed in Applications?",
      handoff: nil)
  }

  private static func statistics() -> Reply {
    let file = dataRoot().appendingPathComponent("browser-stats.json")
    guard let data = try? Data(contentsOf: file),
      let stats = try? JSONDecoder().decode(Stats.self, from: data)
    else {
      return Reply(
        ok: false, message: "Open JobHunter once to see your statistics here.", handoff: nil)
    }
    return Reply(
      ok: true,
      message:
        "\(stats.active) active · \(stats.weeklySubmitted)/\(stats.weeklyTarget) this week · \(stats.interviewing) interviewing",
      handoff: nil, stats: stats)
  }
}
