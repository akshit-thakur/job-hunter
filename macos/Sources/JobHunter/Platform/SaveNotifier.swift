import Foundation
import UserNotifications

/// Confirms an application saved from the browser without a form. Tapping the notification opens the
/// application in JobHunter.
enum SaveNotifier {
  static let applicationIDKey = "applicationID"

  /// `UNUserNotificationCenter` needs a real app bundle; a `swift run` or test binary has none and the
  /// call would trap, so nothing is shown there.
  static var isAvailable: Bool {
    Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
  }

  static func post(saved application: Application) {
    guard isAvailable else { return }
    let title = "Saved \(application.company) – \(application.roleTitle)"
    let body =
      "\(application.status.label) · \(application.source.label) · \(application.workMode.label)"
    let id = application.id
    Task {
      let center = UNUserNotificationCenter.current()
      guard (try? await center.requestAuthorization(options: [.alert])) == true else { return }
      let content = UNMutableNotificationContent()
      content.title = title
      content.body = body
      if let id { content.userInfo = [applicationIDKey: id] }
      let request = UNNotificationRequest(
        identifier: "saved-\(id ?? 0)-\(UUID().uuidString)", content: content, trigger: nil)
      try? await center.add(request)
    }
  }
}
