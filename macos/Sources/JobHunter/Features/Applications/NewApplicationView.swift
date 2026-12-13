import SwiftUI

/// Creates an application from an unsaved draft, with optional screenshots. A failed save keeps the
/// sheet open with the input intact. A likely duplicate is shown first and saved only on a second press.
struct NewApplicationView: View {
  @Environment(\.dismiss) private var dismiss
  let title: String
  let onSave: (Application, [URL], Bool) async -> SaveOutcome
  /// Told whether the form holds anything a quit would lose.
  let reportInput: (Bool) -> Void
  private let draft: Application
  @State private var application: Application
  @State private var error: String?
  @State private var duplicate: Application?
  @State private var saving = false
  @StateObject private var screenshots = PendingScreenshots()

  init(
    draft: Application, title: String = "New Application",
    reportInput: @escaping (Bool) -> Void = { _ in },
    onSave: @escaping (Application, [URL], Bool) async -> SaveOutcome
  ) {
    self.title = title
    self.onSave = onSave
    self.reportInput = reportInput
    self.draft = draft
    _application = State(initialValue: draft)
  }

  var body: some View {
    Form {
      Section {
        ApplicationFormFields(application: $application)
      } header: {
        Text(title).font(.title2.bold())
      }
      PendingScreenshotsSection(pending: screenshots)
      if let duplicate { DuplicateWarning(existing: duplicate) }
      if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
      HStack {
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
        Spacer()
        if saving { ProgressView().controlSize(.small) }
        Button(duplicate == nil ? "Save" : "Save Anyway") { save() }
          .keyboardShortcut(.defaultAction)
          .disabled(saving)
      }
    }
    .formStyle(.grouped).padding().frame(width: 560)
    .dropDestination(for: URL.self) { urls, _ in
      let files = urls.filter(\.isFileURL)
      guard !files.isEmpty else { return false }
      Task { await screenshots.add(files: files) }
      return true
    }
    // A changed company or role is a different application: check for duplicates again.
    .onChange(of: application.company) { duplicate = nil }
    .onChange(of: application.roleTitle) { duplicate = nil }
    // Compared with the draft it opened with, so an untouched duplicate is not counted as input.
    .onChange(of: application != draft || !screenshots.items.isEmpty, initial: true) { _, has in
      reportInput(has)
    }
    .onDisappear {
      reportInput(false)
      screenshots.discardAll()
    }
  }

  private func save() {
    // Two quick Returns can arrive before the button shows as disabled.
    guard !saving else { return }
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
