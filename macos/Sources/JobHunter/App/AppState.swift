import AppKit
import SwiftUI

/// A pending action that would throw away unsaved edits, waiting for the user's answer.
struct DiscardPrompt: Identifiable {
  let id = UUID()
  let proceed: () -> Void
}

struct AppAlert: Identifiable {
  let id = UUID()
  let title: String
  let message: String
}

/// An unsaved application shown in the "New Application" sheet.
struct ApplicationDraft: Identifiable {
  let id = UUID()
  let application: Application
  /// A copy of an existing application rather than a blank form.
  var isDuplicate = false
}

/// What happened when the user asked to create an application.
enum SaveOutcome: Equatable {
  case saved(Application)
  /// Nothing was written: an active application with the same company and role exists. Saving again
  /// with `confirmDuplicate` creates the new one anyway.
  case duplicate(of: Application)
  case failed(String)

  /// The message to show for a failure, or `nil` when the outcome is not a failure.
  var failure: String? {
    if case .failed(let message) = self { return message }
    return nil
  }

  var saved: Application? {
    if case .saved(let application) = self { return application }
    return nil
  }

  /// Text for the warning shown above the form.
  static func duplicateWarning(_ existing: Application) -> String {
    var details = [existing.status.label]
    if let applied = existing.appliedDate, !applied.isEmpty { details.append("applied \(applied)") }
    return "This looks like a duplicate of \(existing.company) — \(existing.roleTitle) "
      + "(\(details.joined(separator: ", "))). Save anyway?"
  }
}

/// The single object that owns the database, list, filters and metrics for every window and the menu bar.
@MainActor final class AppState: ObservableObject {
  static let shared = AppState()

  @Published private(set) var paths: AppPaths
  @Published var database: AppDatabase?
  /// Set by the detail view while it holds edits that are not saved yet.
  @Published var hasUnsavedEdits = false
  @Published var discardPrompt: DiscardPrompt?
  @Published private(set) var applications = [Application]()
  /// The list's search, filters and sort. Saved in UserDefaults so it survives a relaunch, like the web
  /// app's saved filters. Not in the database: it is a preference of this Mac, not data to back up.
  @Published var filter = ApplicationFilter() {
    didSet { if filter != oldValue { Self.saveFilter(filter, to: defaults) } }
  }
  @Published private(set) var metrics = DashboardMetrics()
  /// UserDefaults key for whether the menu bar item is shown (Settings → Menu bar).
  static let showMenuBarItemKey = "showMenuBarItem"
  /// UserDefaults key for whether the menu bar item shows counts (Settings → Menu bar).
  static let showMenuBarCountsKey = "showMenuBarCounts"
  /// UserDefaults key for the saved list filter.
  static let filterKey = "applicationFilter"
  /// Whether the store holds no applications. Settings offers the one-time legacy import only then.
  @Published private(set) var storeIsEmpty = false
  /// Bumped after every reload so open detail views know to refresh.
  @Published private(set) var dataVersion = 0
  @Published var alert: AppAlert?
  @Published var startupError: String?
  @Published var quickAddDraft: CaptureDraft?
  /// Drafts that arrived while Quick Add was already open. They wait rather than replace what the user
  /// is typing, and open one at a time as each sheet closes.
  private(set) var queuedQuickAddDrafts: [CaptureDraft] = []
  static let queuedQuickAddLimit = 20
  @Published var newApplicationDraft: ApplicationDraft?
  /// Set by Quick Add and New Application while they hold input that is not saved yet.
  var formHasInput = false
  /// The application whose last save met a newer stored version; its form offers Reload.
  @Published var editConflictID: Int64?
  /// An application just created from a form, for the list to select once it is shown.
  @Published var revealedApplicationID: Int64?
  /// Set by the main window so non-view code (shortcut, URL handler) can bring it back after it is closed.
  var openMainWindow: (() -> Void)?
  /// Shows "Saved …" after a browser save that needed no review. Replaced in tests.
  var notifySaved: (Application) -> Void = { SaveNotifier.post(saved: $0) }
  /// The supported browser that was in front when Quick Add was opened, for "Use Active Tab".
  private(set) var lastBrowserBundleID: String?

  private let defaults: UserDefaults
  private var reloadTask: Task<Void, Never>?
  static let noStore = "The JobHunter database is not available."

  init(paths: AppPaths = .standard, defaults: UserDefaults = .standard) {
    self.paths = paths
    self.defaults = defaults
    filter = Self.loadFilter(from: defaults)
    openStore()
  }

  static func loadFilter(from defaults: UserDefaults) -> ApplicationFilter {
    guard let data = defaults.data(forKey: filterKey),
      let filter = try? JSONDecoder().decode(ApplicationFilter.self, from: data)
    else { return ApplicationFilter() }
    return filter
  }

  /// The default filter is stored as no value at all, so a fresh install writes nothing.
  static func saveFilter(_ filter: ApplicationFilter, to defaults: UserDefaults) {
    if filter == ApplicationFilter() {
      defaults.removeObject(forKey: filterKey)
    } else if let data = try? JSONEncoder().encode(filter) {
      defaults.set(data, forKey: filterKey)
    }
  }

  /// Repairs anything an interrupted session left behind, then opens the store, or records why it could
  /// not be opened so the UI can offer recovery.
  func openStore() {
    let launched = Date()
    var recovery = RecoveryService.beforeOpening(paths)
    if case .incomplete(let count) = recovery.swap {
      // Opening now could create an empty store in the database's place.
      database = nil
      startupError =
        "A restore or import was interrupted and \(count) item(s) could not be moved back. Nothing was deleted. The planned moves are listed in \(paths.staging.appendingPathComponent(StoreSwap.journalName).path); put each item back, then reopen JobHunter."
      return
    }
    if let problem = paths.missingStoreProblem() {
      database = nil
      startupError = problem
      return
    }
    do {
      let opened = try AppDatabase(path: paths.database)
      database = opened
      _ = AutosaveToken.current(in: paths.root)  // so the browser helper can read it
      startupError = nil
      let paths = self.paths
      Task {
        if let referenced = try? await opened.storedImagePaths() {
          // Walks every attachment, so not on the main thread.
          let result = await Task.detached {
            RecoveryService.quarantineUnrecordedFiles(
              paths: paths, referenced: referenced, olderThan: launched)
          }.value
          recovery.quarantined = result.files
          recovery.quarantineFolder = result.folder
        }
        if !recovery.isEmpty {
          inform(recovery.summary, title: "Recovered after an interrupted session")
        }
        await reload()
      }
    } catch {
      database = nil
      startupError = error.localizedDescription
    }
  }

  // MARK: Unsaved edits

  /// Runs `action` now, or after the user agrees to discard unsaved edits.
  func proceedDiscardingEdits(_ action: @escaping () -> Void) {
    if hasUnsavedEdits {
      discardPrompt = DiscardPrompt(proceed: action)
    } else {
      action()
    }
  }

  func confirmDiscard(_ prompt: DiscardPrompt) {
    hasUnsavedEdits = false
    discardPrompt = nil
    prompt.proceed()
  }

  /// What quitting now would throw away, in words for the question asked first. Empty when nothing.
  var unsavedWorkOnQuit: [String] {
    var reasons: [String] = []
    if hasUnsavedEdits {
      reasons.append("The application you are editing has changes that are not saved.")
    }
    if formHasInput, quickAddDraft != nil || newApplicationDraft != nil {
      reasons.append(
        (quickAddDraft != nil ? "Quick Add" : "New Application") + " has input that is not saved.")
    }
    if !queuedQuickAddDrafts.isEmpty {
      reasons.append(
        "\(queuedQuickAddDrafts.count) browser capture(s) are waiting to open in Quick Add.")
    }
    return reasons
  }

  // MARK: Data folder

  /// Switches to another data folder (or back to the default with `nil`) and opens the store there.
  /// The previous store is simply closed; nothing in either folder is moved or deleted.
  func useDataFolder(_ folder: URL?) {
    let defaults = UserDefaults(suiteName: AppPaths.sharedDefaultsSuite)
    if let folder {
      defaults?.set(folder.standardizedFileURL.path, forKey: AppPaths.dataFolderKey)
    } else {
      defaults?.removeObject(forKey: AppPaths.dataFolderKey)
    }
    switchStore(to: AppPaths.standard)
  }

  /// Opens the store at `paths`. Separate from `useDataFolder` so tests can avoid shared preferences.
  func switchStore(to newPaths: AppPaths) {
    hasUnsavedEdits = false
    database = nil
    applications = []
    metrics = DashboardMetrics()
    paths = newPaths
    openStore()
  }

  // MARK: Messages

  func report(_ error: Error) {
    alert = AppAlert(title: "Something went wrong", message: error.localizedDescription)
  }

  func inform(_ message: String, title: String = "Done") {
    alert = AppAlert(title: title, message: message)
  }

  // MARK: Loading

  /// Reloads run one after another. When `await reload()` returns, the list and metrics reflect every
  /// change made before the call, even if other reloads were requested in between.
  func reload() async {
    let previous = reloadTask
    let task = Task { @MainActor in
      await previous?.value
      await performReload()
    }
    reloadTask = task
    await task.value
  }

  private func performReload() async {
    guard let database else { return }
    do {
      let list = try await database.list(filter)
      let summary = try await database.dashboardMetrics()
      let empty = try await database.isEmpty()
      // The store may have been switched while this was running.
      guard database === self.database else { return }
      applications = list
      metrics = summary
      storeIsEmpty = empty
      dataVersion += 1
      BrowserStats.write(summary, to: paths)
    } catch {
      // A store closed for a restore, import or switch while this ran is not worth reporting.
      guard database === self.database else { return }
      report(error)
    }
  }

  func application(id: Int64) async -> Application? {
    guard let database else { return nil }
    return try? await database.application(id: id)
  }

  func events(for id: Int64) async -> [ApplicationEvent] {
    guard let database else { return [] }
    return (try? await database.events(for: id)) ?? []
  }

  func images(for id: Int64) async -> [ApplicationImage] {
    guard let database else { return [] }
    return (try? await database.images(for: id)) ?? []
  }

  // MARK: Applications

  /// Creates an application with its screenshots, all or nothing. In order: the form is validated, an
  /// active application with the same company and role stops the save unless `confirmDuplicate`, then
  /// every screenshot is validated and staged, and only then are the application, its screenshots and
  /// their events written in one transaction. Screenshots inside the temporary folder are removed after
  /// a successful save; files anywhere else are never touched. The form keeps its input on any outcome
  /// but `.saved`.
  func add(
    _ application: Application, screenshots: [URL] = [], confirmDuplicate: Bool = false,
    reveal: Bool = true
  ) async -> SaveOutcome {
    guard let database else { return .failed(Self.noStore) }
    let input = Self.inferringSource(application)
    do {
      try validate(input)
      if !confirmDuplicate,
        let existing = try await database.duplicateCandidate(
          company: input.company, roleTitle: input.roleTitle)
      {
        return .duplicate(of: existing)
      }
    } catch { return .failed(error.localizedDescription) }

    let root = paths.attachments
    let staged: [ApplicationImage]
    do {
      staged = try await Task.detached { try Self.stage(screenshots, root: root) }.value
    } catch { return .failed(error.localizedDescription) }
    do {
      // Checked again inside the create: another save (a second autosave of the same job, say) may
      // have finished while the screenshots were staged.
      let saved = try await database.create(
        input, attachments: staged, rejectingDuplicate: !confirmDuplicate)
      for screenshot in screenshots { Self.removeTemporary(screenshot) }
      await reload()
      if reveal { revealedApplicationID = saved.id }
      return .saved(saved)
    } catch {
      // Nothing was committed, so the staged files are unreferenced and safe to remove.
      if let service = try? AttachmentService(root: root) {
        for image in staged { service.discardStaged(image) }
      }
      if let duplicate = error as? DuplicateApplication { return .duplicate(of: duplicate.existing) }
      return .failed(error.localizedDescription)
    }
  }

  /// Validates and copies every file into the attachments store, or none: a failure removes the files
  /// already staged by this call.
  nonisolated static func stage(_ files: [URL], root: URL) throws -> [ApplicationImage] {
    guard !files.isEmpty else { return [] }
    let service = try AttachmentService(root: root)
    var staged = [ApplicationImage]()
    do {
      for file in files { staged.append(try service.stage(file, folder: "captures")) }
    } catch {
      for image in staged { service.discardStaged(image) }
      throw error
    }
    return staged
  }

  /// Selects the application in the Applications section, e.g. from the dashboard.
  func reveal(_ id: Int64?) {
    guard let id else { return }
    revealedApplicationID = nil
    revealedApplicationID = id
  }

  func save(_ application: Application) async -> Application? {
    guard let database else { return nil }
    do {
      let saved = try await database.update(Self.inferringSource(application))
      editConflictID = nil
      await reload()
      return saved
    } catch DatabaseError.staleEdit {
      // Shown in the form with a Reload button rather than as an alert that can only be dismissed.
      editConflictID = application.id
      return nil
    } catch {
      report(error)
      return nil
    }
  }

  /// The stored version of an application whose save met a conflicting change, for the form to load.
  func reloadAfterConflict(_ id: Int64) async -> Application? {
    editConflictID = nil
    return await application(id: id)
  }

  /// Legacy forms replace an "Other" source with the one the job URL implies. A legacy value this app
  /// cannot name is also shown as Other, and is kept rather than overwritten.
  static func inferringSource(_ application: Application) -> Application {
    guard application.source == .other, application.unrecognized["source"] == nil,
      let inferred = SourceInference.source(from: application.jdURL)
    else { return application }
    var updated = application
    updated.source = inferred
    return updated
  }

  func setInactive(_ application: Application, inactive: Bool) async -> Application? {
    guard let database, let id = application.id else { return nil }
    do {
      let saved = try await database.setInactive(id: id, inactive: inactive)
      await reload()
      return saved
    } catch {
      report(error)
      return nil
    }
  }

  func bulkUpdate(
    ids: Set<Int64>, status: ApplicationStatus?, source: ApplicationSource?, workMode: WorkMode?
  ) async -> Bool {
    guard let database else { return false }
    do {
      try await database.bulkUpdate(
        ids: Array(ids), status: status, source: source, workMode: workMode)
      await reload()
      return true
    } catch {
      report(error)
      return false
    }
  }

  /// Logging "Rejected", "Withdrawn" or "Offer received" sets that status, as on the website: the
  /// status change writes its own event (and fills a blank applied date), and a typed note follows as
  /// `note_added`. Any other type is recorded as it is.
  func addEvent(_ application: Application, type: String, note: String?) async -> String? {
    guard let database, let id = application.id else { return Self.noStore }
    do {
      if let status = Self.statusSetByActivity[type] {
        try await database.setStatus(id: id, status: status)
        if let note { try await database.addEvent(applicationID: id, type: "note_added", note: note) }
      } else {
        try await database.addEvent(applicationID: id, type: type, note: note)
      }
      await reload()
      return nil
    } catch { return error.localizedDescription }
  }

  static let statusSetByActivity: [String: ApplicationStatus] = [
    ActivityType.rejected.rawValue: .rejected,
    ActivityType.withdrawn.rawValue: .withdrawn,
    ActivityType.offerReceived.rawValue: .offer,
  ]

  // MARK: Duplication

  func duplicate(_ application: Application) async {
    guard let database, let id = application.id else { return }
    do {
      newApplicationDraft = ApplicationDraft(
        application: try await database.duplicateDraft(id: id), isDuplicate: true)
    } catch { report(error) }
  }

  func duplicateLast() async {
    guard let database else { return }
    do {
      guard let latest = try await database.latestApplication() else {
        inform("There is no application to duplicate yet.", title: "Nothing to duplicate")
        return
      }
      await duplicate(latest)
    } catch { report(error) }
  }

  func requestNewApplication() {
    newApplicationDraft = ApplicationDraft(application: Application(company: "", roleTitle: ""))
    showMainWindow()
  }

  // MARK: Attachments

  /// Validates and stages the file first, off the main thread, so nothing is recorded for a file that
  /// failed validation.
  func attach(_ url: URL, to application: Application) async -> Bool {
    guard let database, let id = application.id else { return false }
    let root = paths.attachments
    var staged: ApplicationImage?
    do {
      let image = try await Task.detached {
        try AttachmentService(root: root).stage(url, applicationID: id)
      }.value
      staged = image
      try await database.addImage(image)
      staged = nil
      await reload()
      return true
    } catch {
      // The row was never committed, so the staged file is unreferenced and safe to remove.
      if let staged { try? AttachmentService(root: root).discardStaged(staged) }
      report(error)
      return false
    }
  }

  func setImageInactive(_ image: ApplicationImage, inactive: Bool) async -> Bool {
    guard let database else { return false }
    do {
      try await database.setImageInactive(id: image.id, inactive: inactive)
      await reload()
      return true
    } catch {
      report(error)
      return false
    }
  }

  /// `nil` for a stored path that would lead outside the attachments folder.
  func attachmentURL(for image: ApplicationImage) -> URL? {
    guard AttachmentService.isConfined(storedPath: image.storedPath) else { return nil }
    return paths.attachments.appendingPathComponent(image.storedPath)
  }

  // MARK: Quick capture

  /// Deletes a capture temp file and its private folder, but only inside the temporary folder.
  nonisolated static func removeTemporary(_ url: URL) {
    let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
    let file = url.resolvingSymlinksInPath()
    guard file.path.hasPrefix(temp) else { return }
    try? FileManager.default.removeItem(at: file)
    let folder = file.deletingLastPathComponent()
    if folder.lastPathComponent.hasPrefix("jobhunter-"), folder.path != temp {
      try? FileManager.default.removeItem(at: folder)
    }
  }

  /// Opens Quick Add. A form that is already open is never replaced, so nothing typed or captured in it
  /// is lost; a new draft waits until it closes.
  func presentQuickAdd(_ draft: CaptureDraft = CaptureDraft()) {
    // Read before the window comes forward: from the menu bar or the global shortcut, the app in front
    // is still the browser the user was looking at.
    lastBrowserBundleID = ActiveBrowserTabReader.frontmostSupportedBrowser() ?? lastBrowserBundleID
    if quickAddDraft == nil {
      quickAddDraft = draft
    } else if !draft.isBlank {
      var waiting = draft
      waiting.notice = [waiting.notice, "This opened after the previous Quick Add was closed."]
        .compactMap { $0 }.joined(separator: " ")
      queuedQuickAddDrafts.append(waiting)
      // A page that keeps sending links must not grow this without end; the oldest give way.
      if queuedQuickAddDrafts.count > Self.queuedQuickAddLimit {
        queuedQuickAddDrafts.removeFirst(queuedQuickAddDrafts.count - Self.queuedQuickAddLimit)
      }
    }
    showMainWindow()
  }

  /// Called when the Quick Add sheet closes: opens the next waiting draft, if any.
  func quickAddDismissed() {
    guard quickAddDraft == nil, !queuedQuickAddDrafts.isEmpty else { return }
    quickAddDraft = queuedQuickAddDrafts.removeFirst()
  }

  /// `jobhunter://quick-add` from the browser helper. With `autosave=1` the application is saved
  /// straight away when it can be; otherwise, or if it needs a look, Quick Add opens prefilled.
  @discardableResult
  func handle(url: URL) -> Task<Void, Never>? {
    guard var draft = CaptureDraft(url: url) else { return nil }
    if draft.autosave, AutosaveToken.matches(draft.token, in: paths.root) {
      return Task { await autosave(draft) }
    } else {
      if draft.autosave {
        // Any page allowed to open jobhunter:// links could ask for this; only the helper knows the token.
        draft.notice = "Not saved automatically: this link did not come from the JobHunter browser helper."
      }
      presentQuickAdd(draft)
      return nil
    }
  }

  /// Saves a browser draft without showing a form, then confirms with a notification. A blank company
  /// or role, a likely duplicate or a failed save opens Quick Add instead, with the reason shown, so
  /// nothing the browser sent is lost.
  func autosave(_ draft: CaptureDraft) async {
    var draft = draft
    guard let application = draft.application() else {
      draft.notice = "Not saved automatically: a company and a role are needed."
      presentQuickAdd(draft)
      return
    }
    // No reveal: a save from the browser must not switch sections or filters in the window.
    switch await add(application, reveal: false) {
    case .saved(let saved):
      notifySaved(saved)
    case .duplicate(let existing):
      draft.notice = "Not saved automatically. " + SaveOutcome.duplicateWarning(existing)
      draft.duplicateOf = existing
      presentQuickAdd(draft)
    case .failed(let message):
      draft.notice = "Not saved automatically: \(message)"
      presentQuickAdd(draft)
    }
  }

  /// Brings the main window forward, reopening it if it was closed. Does nothing without an application
  /// object (tests).
  func showMainWindow() {
    guard let app = NSApp as NSApplication? else { return }
    app.setActivationPolicy(.regular)
    app.activate(ignoringOtherApps: true)
    let main = app.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true }
    if let main {
      if main.isMiniaturized { main.deminiaturize(nil) }
      main.makeKeyAndOrderFront(nil)
    } else {
      openMainWindow?()
    }
  }

  /// Like Docker Desktop: once the last window closes, JobHunter leaves the Dock and ⌘Tab and lives on
  /// in the menu bar. `showMainWindow` brings the Dock icon back. Only while the menu bar item is shown,
  /// or there would be no way back to the app.
  func windowWillClose(_ closing: NSWindow?) {
    let menuBarShown =
      UserDefaults.standard.object(forKey: Self.showMenuBarItemKey) as? Bool ?? true
    let othersOpen = NSApp.windows.contains {
      $0 !== closing && $0.isVisible && $0.canBecomeMain && !($0 is NSPanel)
    }
    guard menuBarShown, closing?.canBecomeMain == true, !othersOpen else { return }
    NSApp.setActivationPolicy(.accessory)
  }

  // MARK: Settings

  func setWeeklyTarget(_ target: Int) async {
    guard let database else { return }
    do {
      try await database.setWeeklyTarget(target)
      await reload()
    } catch { report(error) }
  }
}
