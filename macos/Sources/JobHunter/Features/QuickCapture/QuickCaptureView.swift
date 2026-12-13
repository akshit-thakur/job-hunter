import AppKit
import SwiftUI

/// Fast logging of an application that was just submitted. The source and work mode saved are exactly
/// the ones shown here, and nothing is written until the user presses Save.
struct QuickCaptureView: View {
  @Environment(\.dismiss) private var dismiss
  let onSave: (Application, [URL], Bool) async -> SaveOutcome
  /// Told whether the form holds anything a quit would lose.
  let reportInput: (Bool) -> Void
  /// The supported browser that was in front when Quick Add opened.
  let lastBrowserBundleID: String?
  /// Why an automatic save from the browser did not happen.
  let notice: String?
  @State private var company: String
  @State private var role: String
  @State private var url: String
  @State private var notes: String
  /// `nil` means "decide from the URL".
  @State private var source: ApplicationSource?
  @State private var workMode: WorkMode
  @StateObject private var screenshots = PendingScreenshots()
  @State private var duplicate: Application?
  @State private var capturing = false
  @State private var saving = false
  @State private var error: String?
  @State private var tabMessage: String?
  @State private var tabNeedsPermission = false
  @State private var canRecordScreen = CaptureService.hasScreenRecordingPermission

  init(
    draft: CaptureDraft, lastBrowserBundleID: String? = nil,
    reportInput: @escaping (Bool) -> Void = { _ in },
    onSave: @escaping (Application, [URL], Bool) async -> SaveOutcome
  ) {
    self.onSave = onSave
    self.reportInput = reportInput
    self.lastBrowserBundleID = lastBrowserBundleID
    notice = draft.notice
    _company = State(initialValue: draft.company)
    _role = State(initialValue: draft.role)
    _url = State(initialValue: draft.url)
    _notes = State(initialValue: draft.notes)
    _source = State(initialValue: draft.source)
    _workMode = State(initialValue: draft.workMode ?? .unknown)
    _duplicate = State(initialValue: draft.duplicateOf)
  }

  private var resolvedSource: ApplicationSource {
    source ?? CaptureService().inferredSource(from: url)
  }

  private var application: Application? {
    CaptureDraft.application(
      company: company, role: role, url: url, notes: notes, source: source, workMode: workMode)
  }

  private var canSave: Bool { !saving && application != nil }

  private var hasInput: Bool {
    !screenshots.items.isEmpty
      || [company, role, url, notes].contains {
        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      }
  }

  var body: some View {
    Form {
      if let notice {
        Label(notice, systemImage: "info.circle").foregroundStyle(.secondary)
      }
      Section {
        TextField("Company", text: $company)
        TextField("Role", text: $role)
        TextField("Job posting URL", text: $url)
        activeTabRow
        Picker("Source", selection: $source) {
          Text("Automatic (\(CaptureService().inferredSource(from: url).label))")
            .tag(ApplicationSource?.none)
          ForEach(ApplicationSource.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
        }
        Picker("Work mode", selection: $workMode) {
          ForEach(WorkMode.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        TextField("Notes", text: $notes, axis: .vertical).lineLimit(2...6)
      } header: {
        Text("Quick Add").font(.title2.bold())
      }
      PendingScreenshotsSection(pending: screenshots) {
        Button(
          screenshots.items.isEmpty ? "Capture Screenshot…" : "Capture Another…",
          systemImage: "camera.viewfinder"
        ) { capture() }
        .disabled(capturing)
      }
      if !canRecordScreen {
        VStack(alignment: .leading, spacing: 4) {
          Text(CaptureService.missingPermissionNote).font(.caption).foregroundStyle(.orange)
          Button("Open Screen Recording Settings") {
            NSWorkspace.shared.open(CaptureService.screenRecordingSettingsURL)
          }
          .buttonStyle(.link).font(.caption)
        }
      }
      if capturing { Text("Select an area on screen. Press Esc to cancel.").font(.caption) }
      if let duplicate { DuplicateWarning(existing: duplicate) }
      if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
      Text("Saves as: Applied · \(resolvedSource.label) · \(workMode.label)")
        .font(.caption).foregroundStyle(.secondary)
      HStack {
        // Disabled while saving: cancelling then would leave the outcome unknown to the user.
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
        Spacer()
        if saving { ProgressView().controlSize(.small) }
        Button(duplicate == nil ? "Save Application" : "Save Anyway") { save() }
          .keyboardShortcut(.defaultAction).disabled(!canSave)
      }
    }
    .formStyle(.grouped).padding().frame(width: 520)
    .dropDestination(for: URL.self) { urls, _ in
      let files = urls.filter(\.isFileURL)
      guard !files.isEmpty else { return false }
      Task { await screenshots.add(files: files) }
      return true
    }
    .onChange(of: company) { duplicate = nil }
    .onChange(of: role) { duplicate = nil }
    .onChange(of: hasInput, initial: true) { _, has in reportInput(has) }
    .onDisappear {
      reportInput(false)
      screenshots.discardAll()
    }
  }

  /// "Use Active Tab" fills the URL, role and company from a browser's current tab. The button reads
  /// the browser that was in front when Quick Add opened; its menu lists every running browser.
  @ViewBuilder private var activeTabRow: some View {
    let running = ActiveBrowserTabReader.runningBrowsers()
    VStack(alignment: .leading, spacing: 4) {
      Menu {
        if running.isEmpty { Text("No supported browser is running") }
        ForEach(running) { browser in
          Button("From \(browser.name)") { useTab(browser) }
        }
      } label: {
        Label("Use Active Tab", systemImage: "globe")
      } primaryAction: {
        if let browser = ActiveBrowserTabReader.preferredBrowser(
          lastFrontmost: lastBrowserBundleID)
        {
          useTab(browser)
        } else {
          tabMessage =
            running.isEmpty
            ? ActiveBrowserTabReader.Failure.noSupportedBrowser.message
            : "Several browsers are open. Choose one from the menu."
          tabNeedsPermission = false
        }
      }
      .fixedSize()
      if let tabMessage {
        Text(tabMessage).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
      }
      if tabNeedsPermission {
        Button("Open Automation Settings") {
          NSWorkspace.shared.open(ActiveBrowserTabReader.automationSettingsURL)
        }
        .buttonStyle(.link).font(.caption)
      }
    }
  }

  private func useTab(_ browser: ActiveBrowserTabReader.Browser) {
    switch ActiveBrowserTabReader.read(browser) {
    case .success(let tab):
      let filled = ActiveBrowserTabReader.fill(company: company, role: role, url: url, from: tab)
      company = filled.company
      role = filled.role
      url = filled.url
      tabMessage = "From \(browser.name): \(tab.title.isEmpty ? tab.url : tab.title)"
      tabNeedsPermission = false
    case .failure(let failure):
      tabMessage = failure.message
      tabNeedsPermission = failure.needsPermission
    }
  }

  private func capture() {
    capturing = true
    error = nil
    Task {
      defer {
        capturing = false
        canRecordScreen = CaptureService.hasScreenRecordingPermission
      }
      do {
        guard let file = try await CaptureService().captureScreenshot() else { return }
        if !screenshots.append(file) { error = "The capture could not be read as an image." }
      } catch { self.error = error.localizedDescription }
    }
  }

  private func save() {
    // Two quick Returns can arrive before the button shows as disabled.
    guard !saving, let application else { return }
    saving = true
    error = nil
    let confirmDuplicate = duplicate != nil
    Task {
      let outcome = await onSave(application, screenshots.urls, confirmDuplicate)
      saving = false
      switch outcome {
      case .saved:
        screenshots.markSaved()
        dismiss()
      case .duplicate(let existing): duplicate = existing
      case .failed(let message): error = message
      }
    }
  }
}
