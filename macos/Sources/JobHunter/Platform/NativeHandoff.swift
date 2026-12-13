import Foundation

/// A prefilled, unsaved quick-add form. It comes from the browser integration (`jobhunter://quick-add`)
/// or from the user opening Quick Add by hand. Everything in it is untrusted until the user reviews it.
struct CaptureDraft: Identifiable {
  let id = UUID()
  var company = ""
  var role = ""
  var url = ""
  var notes = ""
  var source: ApplicationSource?
  var workMode: WorkMode?
  /// The browser asked for the application to be saved without review (`autosave=1`).
  var autosave = false
  /// Proof the link came from the browser helper; autosave is honoured only when it matches.
  var token: String?
  /// Why an automatic save did not happen, shown at the top of Quick Add. Set by the app, never by the URL.
  var notice: String?
  /// The application this one looks like a duplicate of, when that stopped an automatic save.
  var duplicateOf: Application?

  init() {}

  /// Nothing to show: an empty Quick Add, as from the menu or the global shortcut.
  var isBlank: Bool {
    company.isEmpty && role.isEmpty && url.isEmpty && notes.isEmpty && notice == nil
  }

  /// Accepts only `jobhunter://quick-add`. Field lengths are capped, control characters are removed, and
  /// the job URL must be http or https; anything else is dropped rather than carried into the form.
  init?(url: URL) {
    guard url.scheme == "jobhunter", url.host == "quick-add" else { return nil }
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    func value(_ key: String, limit: Int, multiline: Bool = false) -> String {
      Self.clean(
        items.first(where: { $0.name == key })?.value ?? "", limit: limit, multiline: multiline)
    }
    company = value("company", limit: 200)
    role = value("role", limit: 300)
    notes = value("notes", limit: 4000, multiline: true)
    let link = value("url", limit: 2048)
    self.url = Self.isWebURL(link) ? link : ""
    source = ApplicationSource(rawValue: value("source", limit: 40).lowercased())
    workMode = WorkMode(rawValue: value("work_mode", limit: 40).lowercased())
    autosave = ["1", "true", "yes"].contains(value("autosave", limit: 8).lowercased())
    token = value("token", limit: 128).nilIfEmpty
  }

  /// The application this draft describes, or `nil` when company or role is blank. Quick Add and
  /// automatic saves both use this, so they store the same thing: status Applied, applied today, and
  /// the chosen source or else the one the URL implies.
  func application(today: String = DisplayDate.today()) -> Application? {
    Self.application(
      company: company, role: role, url: url, notes: notes, source: source,
      workMode: workMode ?? .unknown, today: today)
  }

  static func application(
    company: String, role: String, url: String, notes: String, source: ApplicationSource?,
    workMode: WorkMode, today: String = DisplayDate.today()
  ) -> Application? {
    let company = company.trimmingCharacters(in: .whitespacesAndNewlines)
    let role = role.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !company.isEmpty, !role.isEmpty else { return nil }
    let link = url.trimmingCharacters(in: .whitespacesAndNewlines)
    return Application(
      company: company, roleTitle: role, workMode: workMode,
      source: source ?? CaptureService().inferredSource(from: link),
      jdURL: link.isEmpty ? nil : link, status: .applied, appliedDate: today,
      notes: notes.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty)
  }

  static func isWebURL(_ text: String) -> Bool {
    guard !text.isEmpty, let parsed = URL(string: text),
      let scheme = parsed.scheme?.lowercased(), ["http", "https"].contains(scheme),
      parsed.host?.isEmpty == false
    else { return false }
    return true
  }

  static func clean(_ text: String, limit: Int, multiline: Bool = false) -> String {
    let filtered = text.unicodeScalars.filter { scalar in
      if scalar == "\n" || scalar == "\t" { return multiline }
      return !CharacterSet.controlCharacters.contains(scalar)
    }
    return String(String.UnicodeScalarView(filtered)).trimmingCharacters(
      in: .whitespacesAndNewlines
    )
    .prefix(limit).description
  }
}
