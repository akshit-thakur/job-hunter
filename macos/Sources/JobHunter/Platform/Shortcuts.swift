import AppKit
import Carbon.HIToolbox

/// A system-wide keyboard shortcut. It uses the Carbon hot-key API, which works without Accessibility
/// permission. Registration can fail if another app already owns the combination.
@MainActor final class GlobalShortcut {
  static let shared = GlobalShortcut()

  private var hotKey: EventHotKeyRef?
  private var handler: EventHandlerRef?
  private var action: (() -> Void)?
  private(set) var isRegistered = false
  /// How many times the event handler was installed. It must stay at one however often the main window
  /// reopens and registers again; tests check this.
  private(set) var handlerInstallCount = 0

  /// Command-Shift-J, the legacy quick-log shortcut.
  static let defaultKeyCode = UInt32(kVK_ANSI_J)
  static let defaultModifiers = UInt32(cmdKey | shiftKey)

  /// Safe to call repeatedly (every time the main window appears): the event handler is installed once,
  /// the hot key is registered once it succeeds, and later calls only replace the action.
  @discardableResult
  func register(
    keyCode: UInt32 = defaultKeyCode, modifiers: UInt32 = defaultModifiers,
    action: @escaping () -> Void
  ) -> Bool {
    self.action = action
    if handler == nil {
      var spec = EventTypeSpec(
        eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
      let installed = InstallEventHandler(
        GetApplicationEventTarget(),
        { _, _, userData in
          guard let userData else { return noErr }
          let shortcut = Unmanaged<GlobalShortcut>.fromOpaque(userData).takeUnretainedValue()
          // Hot-key events are delivered on the main thread.
          MainActor.assumeIsolated { shortcut.action?() }
          return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
      guard installed == noErr else {
        handler = nil
        return false
      }
      handlerInstallCount += 1
    }
    if hotKey == nil {
      let id = EventHotKeyID(signature: OSType(0x4A48_4B59), id: 1)  // "JHKY"
      let status = RegisterEventHotKey(
        keyCode, modifiers, id, GetApplicationEventTarget(), 0, &hotKey)
      if status != noErr { hotKey = nil }
    }
    isRegistered = hotKey != nil
    return isRegistered
  }

  /// Removes the hot key and the handler. Only tests need this; the app keeps its shortcut until it quits.
  func unregister() {
    if let hotKey { UnregisterEventHotKey(hotKey) }
    if let handler { RemoveEventHandler(handler) }
    hotKey = nil
    handler = nil
    action = nil
    isRegistered = false
  }
}
