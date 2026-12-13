import AppKit
import SwiftUI

struct SettingsView: View {
  @EnvironmentObject var state: AppState
  @State private var target = AppDatabase.defaultWeeklyTarget
  /// False until the stored target has been read, so a click cannot write over it with the default.
  @State private var targetLoaded = false
  @State private var browser = BrowserHostInstaller.Browser.firefox
  @State private var extensionID = BrowserHostInstaller.defaultFirefoxExtensionID
  @State private var installMessage: String?
  @State private var installFailed = false
  @AppStorage(AppState.showMenuBarItemKey) private var showMenuBarItem = true
  @AppStorage(AppState.showMenuBarCountsKey) private var showMenuBarCounts = true

  var body: some View {
    Form {
      Section("Dashboard") {
        Stepper(
          "Weekly application target: \(target)", value: $target, in: 1...1000
        )
        .disabled(!targetLoaded)
        .onChange(of: target) { _, new in
          guard targetLoaded, new != state.metrics.weeklyTarget else { return }
          Task { await state.setWeeklyTarget(new) }
        }
      }

      Section("Quick Add shortcut") {
        LabeledContent("In JobHunter", value: "⌘⇧N")
        LabeledContent(
          "From any app", value: GlobalShortcut.shared.isRegistered ? "⌘⇧J" : "Unavailable")
        if !GlobalShortcut.shared.isRegistered {
          Text(
            "⌘⇧J is probably used by another app. Quick Add is still in the menu bar item and in JobHunter's File menu."
          )
          .font(.caption).foregroundStyle(.secondary)
        }
      }

      Section("Menu bar") {
        Toggle("Show JobHunter in the menu bar", isOn: $showMenuBarItem)
        Toggle("Show counts in the menu bar", isOn: $showMenuBarCounts)
          .disabled(!showMenuBarItem)
        Text(
          "With the window closed, JobHunter stays in the menu bar only, out of the Dock and ⌘Tab. Hide the item and it keeps its Dock icon instead; ⌘⇧J still opens Quick Add."
        ).font(.caption).foregroundStyle(.secondary)
      }

      Section("Your data") {
        LabeledContent("Location") {
          Text(state.paths.root.path).textSelection(.enabled).lineLimit(2)
        }
        HStack {
          Button("Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([state.paths.nearestExistingFolder])
          }
          Button("Use Another Folder…") {
            state.proceedDiscardingEdits { DataFolderPicker.choose(for: state) }
          }
          if state.paths.isCustom {
            Button("Use the Default Location") {
              state.proceedDiscardingEdits { state.useDataFolder(nil) }
            }
          }
        }
        Text(
          "Switching folders only changes which data JobHunter opens. Nothing is moved or deleted."
        )
        .font(.caption).foregroundStyle(.secondary)
      }

      // Only for a fresh store: once there is data, importing would replace it.
      if state.storeIsEmpty {
        Section("Import from the original JobHunter") {
          Text(
            "Copies the Docker version's applications, history and screenshots into this app. The original is only read, never changed, and the result is checked row by row before it replaces anything."
          ).font(.caption).foregroundStyle(.secondary)
          Button("Import Original Data…") { state.chooseLegacyDataToImport() }
        }
      }

      Section("Browser integration") {
        Picker("Browser", selection: $browser) {
          ForEach(BrowserHostInstaller.Browser.allCases) { Text($0.label).tag($0) }
        }
        .onChange(of: browser) { old, new in
          // Chromium browsers share extension ids, so keep the one already typed.
          if !(old.usesChromeManifest && new.usesChromeManifest) {
            extensionID = new.usesChromeManifest ? "" : BrowserHostInstaller.defaultFirefoxExtensionID
          }
          installMessage = nil
        }
        TextField(
          browser.usesChromeManifest ? "Extension ID (32 letters)" : "Extension ID",
          text: $extensionID)
        HStack {
          Button("Install Browser Helper") { install() }
          if browser.usesChromeManifest {
            Button("Install for All Chromium Browsers") { installChromiumFamily() }
          }
          switch BrowserHostInstaller.installState(for: browser) {
          case .notInstalled: EmptyView()
          case .installed:
            Label("Installed", systemImage: "checkmark.circle").foregroundStyle(.green)
          case .helperMissing:
            Label("Installed, but the helper is missing", systemImage: "exclamationmark.triangle")
              .foregroundStyle(.orange)
          }
        }
        if let installMessage {
          Text(installMessage).font(.caption).foregroundStyle(installFailed ? .red : .secondary)
            .textSelection(.enabled)
        }
        Text(
          "The helper passes the page title and link to JobHunter. With \"Save straight away\" on in the popup, JobHunter saves it and shows a notification; a likely duplicate or a missing field opens Quick Add instead. The helper never opens your data."
        ).font(.caption).foregroundStyle(.secondary)
        Text(
          "Safari needs no helper: the extension is built into JobHunter. Turn it on in Safari → Settings → Extensions."
        ).font(.caption).foregroundStyle(.secondary)
      }
    }
    .formStyle(.grouped).frame(width: 560).padding()
    .task {
      await state.reload()  // metrics may not have been loaded yet
      target = state.metrics.weeklyTarget
      targetLoaded = true
    }
  }

  private func install() {
    do {
      let file = try BrowserHostInstaller.install(
        browser: browser, extensionID: extensionID.trimmingCharacters(in: .whitespaces))
      installFailed = false
      installMessage = "Installed \(file.path). Restart the browser to use it."
    } catch {
      installFailed = true
      installMessage = error.localizedDescription
    }
  }

  private func installChromiumFamily() {
    do {
      let browsers = try BrowserHostInstaller.installForChromiumFamily(
        extensionID: extensionID.trimmingCharacters(in: .whitespaces))
      installFailed = false
      installMessage =
        "Installed for \(browsers.map(\.label).joined(separator: ", ")). Restart those browsers to use it."
    } catch {
      installFailed = true
      installMessage = error.localizedDescription
    }
  }
}
