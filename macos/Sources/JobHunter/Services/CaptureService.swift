import CoreGraphics
import Foundation

public struct CaptureService: Sendable {
  public init() {}

  /// Shown in Quick Add when JobHunter lacks Screen Recording permission. The capture is not blocked:
  /// it still works, but may show only the desktop picture.
  static let missingPermissionNote =
    "JobHunter does not have Screen Recording permission, so a capture may show only the desktop. "
    + "Turn it on in System Settings → Privacy & Security → Screen & System Audio Recording, "
    + "then quit and reopen JobHunter."
  static let screenRecordingSettingsURL = URL(
    string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!

  /// Never asks: `CGRequestScreenCaptureAccess` would show the system prompt.
  static var hasScreenRecordingPermission: Bool { CGPreflightScreenCaptureAccess() }
  /// Runs macOS's interactive capture UI without blocking the app. The system handles the
  /// screen-recording permission prompt. Returns `nil` when the user cancels.
  public func captureScreenshot() async throws -> URL? {
    let stamp = DateFormatter()
    stamp.locale = Locale(identifier: "en_US_POSIX")
    stamp.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
    let url = try Self.temporaryFile(named: "Screenshot \(stamp.string(from: Date())).png")
    return try await withCheckedThrowingContinuation { continuation in
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
      process.arguments = ["-i", url.path]
      process.terminationHandler = { finished in
        let captured =
          finished.terminationStatus == 0 && FileManager.default.fileExists(atPath: url.path)
        // Cancelled: remove the private folder made for this capture.
        if !captured { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        continuation.resume(returning: captured ? url : nil)
      }
      do { try process.run() } catch { continuation.resume(throwing: error) }
    }
  }

  /// A path in a fresh temporary folder, so the file keeps a readable name (it becomes the screenshot's
  /// stored name) without colliding with another capture.
  public static func temporaryFile(named name: String) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "jobhunter-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.appendingPathComponent(name)
  }

  public func inferredSource(from url: String) -> ApplicationSource {
    SourceInference.source(from: url) ?? .other
  }
}
