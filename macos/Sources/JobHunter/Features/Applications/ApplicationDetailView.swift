import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Read-only by default. "Edit" switches to a form whose changes only persist on Save; Cancel discards them.
struct ApplicationDetailView: View {
  @EnvironmentObject var state: AppState
  @State private var application: Application
  @State private var draft: Application
  @State private var isEditing = false
  @State private var busy = false
  @State private var events = [ApplicationEvent]()
  @State private var images = [ApplicationImage]()
  @State private var showImporter = false
  @State private var showActivity = false
  @State private var dropTargeted = false

  init(application: Application) {
    _application = State(initialValue: application)
    _draft = State(initialValue: application)
  }

  private var isInactive: Bool { application.inactiveAt != nil }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 20) {
        header
        if isInactive { inactiveBanner }
        if isEditing, application.id != nil, state.editConflictID == application.id {
          conflictBanner
        }
        if isEditing { editor } else { fields }
        screenshots
          .padding(dropTargeted ? 6 : 0)
          .overlay {
            if dropTargeted {
              RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 2)
            }
          }
          .dropDestination(for: URL.self) { urls, _ in
            attachDropped(urls)
            return true
          } isTargeted: {
            dropTargeted = $0
          }
        activity
      }.padding()
    }
    .toolbar { toolbar }
    .task(id: state.dataVersion) { await refresh() }
    .onChange(of: draft) { _, _ in trackEdits() }
    .onChange(of: isEditing) { _, _ in trackEdits() }
    .onDisappear { state.hasUnsavedEdits = false }
    .fileImporter(
      isPresented: $showImporter, allowedContentTypes: [.png, .jpeg, .gif, .webP]
    ) { result in
      if case .success(let url) = result {
        Task {
          // Files picked in the open panel are security-scoped when sandboxed; harmless otherwise.
          let accessing = url.startAccessingSecurityScopedResource()
          defer { if accessing { url.stopAccessingSecurityScopedResource() } }
          if await state.attach(url, to: application) { await refresh() }
        }
      }
    }
    .sheet(isPresented: $showActivity) {
      ActivityEntryView { type, note in
        let failure = await state.addEvent(application, type: type, note: note)
        if failure == nil { await refresh() }
        return failure
      }
    }
  }

  // MARK: Sections

  private var header: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(application.roleTitle.isEmpty ? "Untitled role" : application.roleTitle)
        .font(.title.bold())
      HStack {
        Text(application.company.isEmpty ? "No company" : application.company).font(.title3)
          .foregroundStyle(.secondary)
        StatusBadge(status: application.status)
      }
    }
  }

  private var inactiveBanner: some View {
    Label(
      "This application is inactive. It is hidden from totals and the default list.",
      systemImage: "pause.circle"
    )
    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
    .background(.yellow.opacity(0.18), in: RoundedRectangle(cornerRadius: 8))
  }

  private var conflictBanner: some View {
    HStack {
      Label(DatabaseError.staleEdit.localizedDescription, systemImage: "exclamationmark.triangle")
      Spacer()
      Button("Reload") { Task { await reloadAfterConflict() } }
    }
    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
    .background(.orange.opacity(0.18), in: RoundedRectangle(cornerRadius: 8))
  }

  private var fields: some View {
    VStack(alignment: .leading, spacing: 8) {
      row("Source", label(application.source.label, column: "source"))
      row("Work mode", label(application.workMode.label, column: "work_mode"))
      if let raw = application.unrecognized["status"] {
        LabeledContent("Status") {
          Text("stored as \u{201C}\(raw)\u{201D}").foregroundStyle(.orange)
        }
      }
      if !application.unrecognized.isEmpty {
        Text(
          "Some values came from the original app and have no name here. They are kept exactly as stored unless you choose a different value."
        ).font(.caption).foregroundStyle(.secondary)
      }
      row("Location", application.location)
      row("Applied", application.appliedDate.map(DisplayDate.text))
      row("Salary", salaryText)
      if let link = application.jdURL, !link.isEmpty {
        LabeledContent("Job URL") {
          if CaptureDraft.isWebURL(link), let url = URL(string: link) {
            Link(link, destination: url).lineLimit(1).truncationMode(.middle)
          } else {
            Text(link).textSelection(.enabled)
          }
        }
      }
      if let text = application.jobDescription, !text.isEmpty {
        LabeledContent("Job description") { Text(text).textSelection(.enabled) }
      }
      if let text = application.notes, !text.isEmpty {
        LabeledContent("Notes") { Text(text).textSelection(.enabled) }
      }
    }
  }

  private func label(_ shown: String, column: String) -> String {
    guard let raw = application.unrecognized[column] else { return shown }
    return "\(shown) (stored as \u{201C}\(raw)\u{201D})"
  }

  private func row(_ label: String, _ value: String?) -> some View {
    LabeledContent(label) { Text(value?.isEmpty == false ? value! : "—").textSelection(.enabled) }
  }

  private var salaryText: String? {
    switch (application.salaryMin, application.salaryMax) {
    case (nil, nil): return nil
    case (let low?, nil): return "from \(low.formatted())"
    case (nil, let high?): return "up to \(high.formatted())"
    case (let low?, let high?): return "\(low.formatted()) – \(high.formatted())"
    }
  }

  private var editor: some View {
    // Columns rather than grouped: a grouped form scrolls on its own inside this ScrollView and
    // right-aligns long text such as the job description.
    Form { ApplicationFormFields(application: $draft) }.formStyle(.columns)
  }

  private var screenshots: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Drop image files here to attach them.").font(.caption).foregroundStyle(.secondary)
      HStack {
        Text("Screenshots").font(.headline)
        Spacer()
        Button("Add Screenshot…", systemImage: "photo.badge.plus") { showImporter = true }
      }
      if images.isEmpty {
        Text("No screenshots yet.").foregroundStyle(.secondary)
      } else {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 12)], spacing: 12) {
          ForEach(images) { image in
            ScreenshotTile(image: image, url: state.attachmentURL(for: image)) {
              Task {
                if await state.setImageInactive(image, inactive: image.inactiveAt == nil) {
                  await refresh()
                }
              }
            }
          }
        }
      }
    }
  }

  private func attachDropped(_ urls: [URL]) {
    let files = urls.filter(\.isFileURL)
    guard !files.isEmpty else {
      state.inform(
        "Drop image files from Finder. Images dragged from a web page are not files yet; save them first.",
        title: "Nothing attached")
      return
    }
    Task {
      for file in files { _ = await state.attach(file, to: application) }
      await refresh()
    }
  }

  private func trackEdits() {
    state.hasUnsavedEdits = isEditing && draft != application
  }

  private var activity: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Activity").font(.headline)
        Spacer()
        Button("Add Activity…", systemImage: "plus.bubble") { showActivity = true }
      }
      if events.isEmpty {
        Text("No activity recorded.").foregroundStyle(.secondary)
      }
      ForEach(events) { event in
        VStack(alignment: .leading, spacing: 2) {
          HStack {
            Text(ActivityType.label(for: event.eventType)).font(.subheadline.weight(.semibold))
            Spacer()
            Text(DisplayDate.text(event.occurredAt)).font(.caption).foregroundStyle(.secondary)
          }
          if let change = event.statusChangeText { Text(change).foregroundStyle(.secondary) }
          if let note = event.note, !note.isEmpty { Text(note).textSelection(.enabled) }
        }
        Divider()
      }
    }
  }

  // MARK: Toolbar

  @ToolbarContentBuilder private var toolbar: some ToolbarContent {
    ToolbarItemGroup {
      if isEditing {
        Button("Cancel") {
          draft = application
          isEditing = false
          state.editConflictID = nil
        }
        Button("Save") { Task { await save() } }.disabled(busy).keyboardShortcut("s")
      } else {
        Button("Edit", systemImage: "pencil") {
          draft = application
          isEditing = true
        }
        Button("Duplicate", systemImage: "plus.square.on.square") {
          Task { await state.duplicate(application) }
        }
        Button(
          isInactive ? "Reactivate" : "Deactivate",
          systemImage: isInactive ? "play.circle" : "pause.circle"
        ) { Task { await toggleInactive() } }.disabled(busy)
      }
    }
  }

  // MARK: Actions

  private func refresh() async {
    guard let id = application.id else { return }
    if let fresh = await state.application(id: id) {
      application = fresh
      if !isEditing { draft = fresh }
    }
    events = await state.events(for: id)
    images = await state.images(for: id)
  }

  private func save() async {
    busy = true
    defer { busy = false }
    if let saved = await state.save(draft) {
      application = saved
      draft = saved
      isEditing = false
      await refresh()
    }
    // On failure the alert, or the conflict banner, explains why and the edits stay in the form.
  }

  /// Loads the stored version into the form, which stays open for the edit to be made again.
  private func reloadAfterConflict() async {
    guard let id = application.id, let fresh = await state.reloadAfterConflict(id) else { return }
    application = fresh
    draft = fresh
    events = await state.events(for: id)
    images = await state.images(for: id)
  }

  private func toggleInactive() async {
    busy = true
    defer { busy = false }
    if let saved = await state.setInactive(application, inactive: !isInactive) {
      application = saved
      draft = saved
      await refresh()
    }
  }
}

private struct ScreenshotTile: View {
  let image: ApplicationImage
  /// `nil` when the stored path would lead outside the attachments folder; shown as missing.
  let url: URL?
  let toggle: () -> Void
  @State private var picture: NSImage?
  @State private var missing = false

  var body: some View {
    VStack(spacing: 6) {
      Group {
        if let picture {
          Image(nsImage: picture).resizable().scaledToFit()
        } else if missing {
          Label("File missing", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        } else {
          ProgressView()
        }
      }
      .frame(height: 100).frame(maxWidth: .infinity)
      .opacity(image.inactiveAt == nil ? 1 : 0.35)
      .accessibilityLabel("Screenshot \(image.originalFilename)")
      Text(image.originalFilename).font(.caption).lineLimit(1).truncationMode(.middle)
      if image.inactiveAt != nil {
        Text("Inactive").font(.caption2.weight(.semibold)).foregroundStyle(.orange)
      }
      HStack {
        Button("View") { if let url { NSWorkspace.shared.open(url) } }.disabled(missing)
        Button(image.inactiveAt == nil ? "Deactivate" : "Reactivate", action: toggle)
      }.font(.caption)
    }
    .padding(8)
    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    .task(id: url) {
      let data = await Task.detached { url.flatMap { try? Data(contentsOf: $0) } }.value
      if let data, let loaded = NSImage(data: data) {
        picture = loaded
        missing = false
      } else {
        picture = nil
        missing = true
      }
    }
  }
}
