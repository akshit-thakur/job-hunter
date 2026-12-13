import AppKit
import SwiftUI
import UserNotifications

/// Receives `jobhunter://` links even when no window is open, and keeps the app running when the
/// window is closed, since Quick Add and the menu bar live on.
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
  func applicationDidFinishLaunching(_ notification: Notification) {
    NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification, object: nil, queue: .main
    ) { note in
      let closing = note.object as? NSWindow
      MainActor.assumeIsolated { AppState.shared.windowWillClose(closing) }
    }
    // "This week" and "today" move at midnight; without a reload the menu bar and the browser stats
    // would keep last week's count until something else changed.
    NotificationCenter.default.addObserver(
      forName: .NSCalendarDayChanged, object: nil, queue: .main
    ) { _ in
      Task { @MainActor in await AppState.shared.reload() }
    }
    if SaveNotifier.isAvailable { UNUserNotificationCenter.current().delegate = self }
    // Here rather than when the main window appears: the app can start with its window closed, and
    // ⌘⇧J must work from the first moment. Never in AppState.init, which every test runs.
    MainActor.assumeIsolated {
      GlobalShortcut.shared.register { AppState.shared.presentQuickAdd() }
    }
  }

  /// "Saved …" also shows while JobHunter is the active app.
  func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner])
  }

  /// Clicking "Saved …" opens that application.
  func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let id = (response.notification.request.content.userInfo[SaveNotifier.applicationIDKey]
      as? NSNumber)?.int64Value
    Task { @MainActor in
      AppState.shared.showMainWindow()
      AppState.shared.reveal(id)
    }
    completionHandler()
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    Task { @MainActor in
      for url in urls { AppState.shared.handle(url: url) }
    }
  }

  /// Quitting with unsaved edits, unsaved form input or captures waiting for review asks first.
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    MainActor.assumeIsolated {
      let reasons = AppState.shared.unsavedWorkOnQuit
      guard !reasons.isEmpty else { return .terminateNow }
      let ask = NSAlert()
      ask.messageText = "Quit without saving?"
      ask.informativeText = reasons.joined(separator: "\n")
      ask.addButton(withTitle: "Keep Editing")
      ask.addButton(withTitle: "Quit Anyway")
      return ask.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    if !flag { Task { @MainActor in AppState.shared.showMainWindow() } }
    return true
  }
}

@main struct JobHunterApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
  @StateObject private var state = AppState.shared
  @AppStorage(AppState.showMenuBarItemKey) private var showMenuBarItem = true
  @AppStorage(AppState.showMenuBarCountsKey) private var showMenuBarCounts = true

  var body: some Scene {
    Window("JobHunter", id: "main") {
      ContentView().environmentObject(state).frame(minWidth: 1000, minHeight: 640)
    }
    .defaultSize(width: 1200, height: 780)
    .commands {
      CommandGroup(replacing: .newItem) {
        Button("New Application") { state.requestNewApplication() }
          .keyboardShortcut("n")
        Button("Quick Add…") { state.presentQuickAdd() }
          .keyboardShortcut("n", modifiers: [.command, .shift])
        Button("Duplicate Last Application") { Task { await state.duplicateLast() } }
          .keyboardShortcut("d", modifiers: [.command, .shift])
      }
    }

    // Shows "N Applied" next to the icon and a line of counts in the menu, like the legacy menu-bar
    // client; Settings can turn the counts off or hide the item, and ⌘-dragging it out of the menu bar
    // turns the same setting off. The counts follow every reload, so no polling is needed.
    MenuBarExtra(isInserted: $showMenuBarItem) {
      MenuBarContent(showCounts: showMenuBarCounts).environmentObject(state)
    } label: {
      MenuBarLabel(showCounts: showMenuBarCounts).environmentObject(state)
    }
    // Without the menu bar item, the Dock icon is the only way back in, so it must stay.
    .onChange(of: showMenuBarItem) { _, shown in
      if !shown { NSApp.setActivationPolicy(.regular) }
    }

    Settings { SettingsView().environmentObject(state) }
  }
}

/// The menu bar item's menu. Its buttons also give AppState the window opener, so Open and Quick Add
/// work even when the main window has not appeared since launch.
private struct MenuBarContent: View {
  @EnvironmentObject var state: AppState
  @Environment(\.openWindow) private var openWindow
  let showCounts: Bool

  var body: some View {
    if showCounts {
      Text(MenuBarText.statsLine(state.metrics))
      Divider()
    }
    Button("Quick Add…") {
      setOpener()
      state.presentQuickAdd()
    }
    Button("Open JobHunter") {
      setOpener()
      state.showMainWindow()
    }
    Divider()
    Button("Quit JobHunter") { NSApplication.shared.terminate(nil) }
  }

  private func setOpener() { state.openMainWindow = { openWindow(id: "main") } }
}

/// The menu bar item's title. It is on screen from launch, so it sets the window opener for the
/// global shortcut before the main window has ever appeared.
private struct MenuBarLabel: View {
  @EnvironmentObject var state: AppState
  @Environment(\.openWindow) private var openWindow
  let showCounts: Bool

  var body: some View {
    Group {
      if showCounts {
        Text("\(Image(systemName: "briefcase")) \(MenuBarText.title(state.metrics))")
          .accessibilityLabel("JobHunter, \(MenuBarText.title(state.metrics))")
      } else {
        Image(systemName: "briefcase").accessibilityLabel("JobHunter")
      }
    }
    .onAppear {
      if state.openMainWindow == nil { state.openMainWindow = { openWindow(id: "main") } }
    }
  }
}
