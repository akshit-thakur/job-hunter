import SwiftUI

/// List on the left, details on the right. Selection and filters survive edits, so the user never loses
/// their place (UX-02).
struct ApplicationsView: View {
  @EnvironmentObject var state: AppState
  @State private var selection = Set<Int64>()
  /// An application to select once the list, reloaded with cleared filters, contains it.
  @State private var pendingReveal: Int64?
  /// The application being edited, kept on screen when a search or filter change hides its row, so
  /// unsaved edits are not dropped. Cleared once the edits are saved or discarded.
  @State private var hiddenWhileEditing: Application?

  private var hasActiveFilter: Bool { state.filter != ApplicationFilter() }

  /// Picking another row while the open application has unsaved edits asks before discarding them.
  private var guardedSelection: Binding<Set<Int64>> {
    Binding(
      get: { selection },
      set: { new in
        guard new != selection else { return }
        state.proceedDiscardingEdits { selection = new }
      })
  }

  var body: some View {
    HSplitView {
      // NSSplitView does not stretch its panes vertically on its own; without maxHeight the whole split is
      // centred in the window and runs off the bottom.
      // The sidebar plus both minimums must fit the 1000-point minimum window, or the split view
      // silently collapses the sidebar to make room.
      listPane.frame(minWidth: 320, idealWidth: 420, maxWidth: 640, maxHeight: .infinity)
      detailPane.frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .navigationTitle("Applications")
    .toolbar {
      ToolbarItem {
        Button("New Application", systemImage: "plus") { state.requestNewApplication() }
      }
    }
    // Any filter change reloads after a short pause, so typing in search is not one query per key.
    .task(id: state.filter) {
      try? await Task.sleep(for: .milliseconds(150))
      guard !Task.isCancelled else { return }
      await state.reload()
    }
    .onChange(of: state.applications) { old, applications in
      if state.hasUnsavedEdits, selection.count == 1, let id = selection.first,
        !applications.contains(where: { $0.id == id })
      {
        hiddenWhileEditing =
          old.first(where: { $0.id == id }) ?? hiddenWhileEditing.flatMap { $0.id == id ? $0 : nil }
      } else {
        hiddenWhileEditing = nil
        selection.formIntersection(Set(applications.compactMap(\.id)))
      }
      if let id = pendingReveal, applications.contains(where: { $0.id == id }) {
        pendingReveal = nil
        selection = [id]
      }
    }
    .onChange(of: state.hasUnsavedEdits) { _, unsaved in
      guard !unsaved, hiddenWhileEditing != nil else { return }
      hiddenWhileEditing = nil
      selection.formIntersection(Set(state.applications.compactMap(\.id)))
    }
    .onChange(of: state.revealedApplicationID, initial: true) { _, id in
      guard let id else { return }
      state.revealedApplicationID = nil
      state.proceedDiscardingEdits {
        if state.applications.contains(where: { $0.id == id }) {
          selection = [id]
        } else {
          // Hidden by the current filters: clear them, then select it once the list has reloaded.
          pendingReveal = id
          state.filter = ApplicationFilter()
        }
      }
    }
  }

  // MARK: List

  private var listPane: some View {
    VStack(spacing: 0) {
      filterBar.padding(10)
      Divider()
      List(selection: guardedSelection) {
        ForEach(state.applications) { application in
          ApplicationRow(application: application).tag(application.id ?? -1)
        }
      }
      .contextMenu(forSelectionType: Int64.self) { ids in rowMenu(for: ids) }
      .overlay {
        if state.applications.isEmpty {
          ContentUnavailableView(
            hasActiveFilter ? "No matches" : "No applications",
            systemImage: hasActiveFilter ? "magnifyingglass" : "briefcase",
            description: Text(
              hasActiveFilter
                ? "Nothing matches these filters. Clear them to see everything."
                : "Create an application with the + button, or use Quick Add."))
        }
      }
    }
  }

  private var filterBar: some View {
    VStack(spacing: 8) {
      HStack {
        TextField("Search company, role or location", text: $state.filter.search)
          .textFieldStyle(.roundedBorder)
        Button("Clear") { state.filter = ApplicationFilter() }.disabled(!hasActiveFilter)
      }
      HStack {
        Picker("Status", selection: $state.filter.status) {
          Text("Any status").tag(ApplicationStatus?.none)
          ForEach(ApplicationStatus.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
        }
        Picker("Source", selection: $state.filter.source) {
          Text("Any source").tag(ApplicationSource?.none)
          ForEach(ApplicationSource.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
        }
        Picker("Work mode", selection: $state.filter.workMode) {
          Text("Any mode").tag(WorkMode?.none)
          ForEach(WorkMode.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
        }
      }.labelsHidden()
      HStack {
        Picker("Sort", selection: $state.filter.sort) {
          ForEach(ApplicationSort.allCases, id: \.self) { Text("Sort: \($0.label)").tag($0) }
        }.labelsHidden().fixedSize()
        Picker("Show", selection: $state.filter.visibility) {
          ForEach(ApplicationVisibility.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
        .help("Show active applications, only inactive ones, or all of them")
        Spacer()
        Text("\(state.applications.count) shown").font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  @ViewBuilder private func rowMenu(for ids: Set<Int64>) -> some View {
    if !ids.isEmpty {
      Menu("Set Status") {
        ForEach(ApplicationStatus.allCases, id: \.self) { status in
          Button(status.label) {
            Task {
              _ = await state.bulkUpdate(ids: ids, status: status, source: nil, workMode: nil)
            }
          }
        }
      }
      if ids.count == 1, let id = ids.first,
        let application = state.applications.first(where: { $0.id == id })
      {
        Button("Duplicate") { Task { await state.duplicate(application) } }
        Button(application.inactiveAt == nil ? "Deactivate" : "Reactivate") {
          Task { _ = await state.setInactive(application, inactive: application.inactiveAt == nil) }
        }
      }
    }
  }

  // MARK: Detail

  @ViewBuilder private var detailPane: some View {
    if selection.count == 1, let id = selection.first,
      let application = state.applications.first(where: { $0.id == id })
        ?? hiddenWhileEditing.flatMap({ $0.id == id ? $0 : nil })
    {
      ApplicationDetailView(application: application).id(id)
    } else if selection.count > 1 {
      BulkEditView(ids: selection)
    } else {
      ContentUnavailableView(
        "Select an application", systemImage: "sidebar.right",
        description: Text("Choose one to see its details, or several to edit them together."))
    }
  }
}

private struct ApplicationRow: View {
  let application: Application
  private var isInactive: Bool { application.inactiveAt != nil }

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      HStack {
        Text(application.roleTitle.isEmpty ? "Untitled role" : application.roleTitle)
          .font(.headline).lineLimit(1)
        Spacer()
        StatusBadge(status: application.status)
      }
      HStack {
        Text(application.company.isEmpty ? "No company" : application.company)
          .foregroundStyle(.secondary).lineLimit(1)
        if isInactive {
          Text("Inactive").font(.caption2.weight(.semibold)).foregroundStyle(.orange)
        }
        Spacer()
        if let date = application.appliedDate {
          Text(date).font(.caption).foregroundStyle(.secondary)
        }
      }
    }
    .padding(.vertical, 2)
    .opacity(isInactive ? 0.55 : 1)
    .accessibilityElement(children: .combine)
  }
}

/// Shown when several rows are selected. Every chosen change applies to all of them, or to none.
private struct BulkEditView: View {
  @EnvironmentObject var state: AppState
  let ids: Set<Int64>
  @State private var status: ApplicationStatus?
  @State private var source: ApplicationSource?
  @State private var workMode: WorkMode?
  @State private var result: String?
  @State private var busy = false

  var body: some View {
    Form {
      Section("\(ids.count) applications selected") {
        Picker("Status", selection: $status) {
          Text("No change").tag(ApplicationStatus?.none)
          ForEach(ApplicationStatus.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
        }
        Picker("Source", selection: $source) {
          Text("No change").tag(ApplicationSource?.none)
          ForEach(ApplicationSource.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
        }
        Picker("Work mode", selection: $workMode) {
          Text("No change").tag(WorkMode?.none)
          ForEach(WorkMode.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
        }
        Button("Apply to \(ids.count) Applications") {
          busy = true
          Task {
            let done = await state.bulkUpdate(
              ids: ids, status: status, source: source, workMode: workMode)
            busy = false
            if done {
              result = "Updated \(ids.count) applications."
              status = nil
              source = nil
              workMode = nil
            }
          }
        }.disabled(busy || (status == nil && source == nil && workMode == nil))
        if let result { Text(result).foregroundStyle(.secondary) }
      }
    }.formStyle(.grouped).padding()
  }
}
