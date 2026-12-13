import AppKit
import SwiftUI

enum SidebarItem: String, CaseIterable, Identifiable {
  case dashboard, applications, importExport
  var id: String { rawValue }
  var title: String {
    switch self {
    case .dashboard: "Dashboard"
    case .applications: "Applications"
    case .importExport: "Import / Export"
    }
  }
  var symbol: String {
    switch self {
    case .dashboard: "chart.bar"
    case .applications: "briefcase"
    case .importExport: "square.and.arrow.up.on.square"
    }
  }
}

struct ContentView: View {
  @EnvironmentObject var state: AppState
  @Environment(\.openWindow) private var openWindow
  @SceneStorage("sidebar") private var selection = SidebarItem.applications

  /// Leaving the Applications section would drop unsaved edits, so ask first.
  private var guardedSelection: Binding<SidebarItem?> {
    Binding(
      get: { selection },
      set: { new in
        guard let new, new != selection else { return }
        state.proceedDiscardingEdits { selection = new }
      })
  }

  private var discardBinding: Binding<Bool> {
    Binding(get: { state.discardPrompt != nil }, set: { if !$0 { state.discardPrompt = nil } })
  }

  var body: some View {
    Group {
      if let problem = state.startupError {
        StartupErrorView(message: problem)
      } else {
        NavigationSplitView {
          List(SidebarItem.allCases, selection: guardedSelection) { item in
            Label(item.title, systemImage: item.symbol).tag(item)
          }
          .navigationSplitViewColumnWidth(min: 170, ideal: 190)
        } detail: {
          switch selection {
          case .dashboard: DashboardView()
          case .applications: ApplicationsView()
          case .importExport: PortabilityView()
          }
        }
      }
    }
    .sheet(item: $state.quickAddDraft, onDismiss: { state.quickAddDismissed() }) { draft in
      QuickCaptureView(
        draft: draft, lastBrowserBundleID: state.lastBrowserBundleID,
        reportInput: { state.formHasInput = $0 }
      ) { application, screenshots, confirmDuplicate in
        await state.add(
          application, screenshots: screenshots, confirmDuplicate: confirmDuplicate)
      }
    }
    .sheet(item: $state.newApplicationDraft) { draft in
      NewApplicationView(
        draft: draft.application,
        title: draft.isDuplicate ? "Duplicate Application" : "New Application",
        reportInput: { state.formHasInput = $0 }
      ) { application, screenshots, confirmDuplicate in
        await state.add(
          application, screenshots: screenshots, confirmDuplicate: confirmDuplicate)
      }
    }
    .confirmationDialog(
      "Discard unsaved changes?", isPresented: discardBinding, presenting: state.discardPrompt
    ) { prompt in
      Button("Discard Changes", role: .destructive) { state.confirmDiscard(prompt) }
      Button("Keep Editing", role: .cancel) { state.discardPrompt = nil }
    } message: { _ in
      Text("Your edits to this application have not been saved.")
    }
    .alert(item: $state.alert) { alert in
      Alert(
        title: Text(alert.title), message: Text(alert.message), dismissButton: .default(Text("OK")))
    }
    .onChange(of: state.newApplicationDraft?.id) { _, id in
      if id != nil { selection = .applications }
    }
    .onChange(of: state.revealedApplicationID) { _, id in
      if id != nil { selection = .applications }
    }
    .onAppear {
      state.openMainWindow = { openWindow(id: "main") }
      // Also registered at launch; again here so a combination another app held then is retried.
      GlobalShortcut.shared.register { state.presentQuickAdd() }
    }
    .task { await state.offerLegacyImportIfNeeded() }
  }
}

/// Shown instead of the app when the database cannot be opened. It never offers to create a replacement.
private struct StartupErrorView: View {
  @EnvironmentObject var state: AppState
  let message: String

  // A plain stack rather than ContentUnavailableView, whose actions stretch every button full width.
  var body: some View {
    VStack(spacing: 14) {
      Image(systemName: "exclamationmark.triangle.fill")
        .font(.system(size: 40)).foregroundStyle(.orange)
      Text("JobHunter can't open your data").font(.title2.bold())
      Text(message).multilineTextAlignment(.center).foregroundStyle(.secondary)
        .textSelection(.enabled).frame(maxWidth: 480)
      HStack {
        Button("Restore Backup…") { state.restoreBackup() }
        Button("Use Another Data Folder…") { DataFolderPicker.choose(for: state) }
        Button("Try Again") { state.openStore() }
          .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
      }
      .controlSize(.large).padding(.top, 6)
      HStack(spacing: 18) {
        Button("Show Data Folder") {
          NSWorkspace.shared.activateFileViewerSelecting([state.paths.nearestExistingFolder])
        }
        if state.paths.isCustom {
          Button("Use the Default Location") { state.useDataFolder(nil) }
        }
        Button("Quit JobHunter") { NSApplication.shared.terminate(nil) }
      }
      .buttonStyle(.link).font(.callout)
    }
    .padding(32)
    .frame(minWidth: 520, maxWidth: .infinity, minHeight: 360, maxHeight: .infinity)
  }
}
