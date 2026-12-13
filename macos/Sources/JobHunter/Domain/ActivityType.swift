import Foundation

/// Activity types a user can record by hand. The vocabulary matches the legacy app so history stays
/// readable in both. The app itself also writes the types in `appWrittenLabels`.
public enum ActivityType: String, CaseIterable, Sendable {
  case noteAdded = "note_added"
  case applied
  case followUpSent = "follow_up_sent"
  case replyReceived = "reply_received"
  case interviewScheduled = "interview_scheduled"
  case interviewCompleted = "interview_completed"
  case referralAdded = "referral_added"
  case offerReceived = "offer_received"
  case rejected
  case withdrawn

  public var label: String { Self.label(for: rawValue) }

  /// Types the app writes on its own; they are never offered for manual entry. The web app writes the
  /// same types with the same notes and metadata.
  public static let appWrittenLabels: [String: String] = [
    "created": "Created",
    "status_changed": "Status changed",
    "deactivated": "Deactivated",
    "reactivated": "Reactivated",
    "image_added": "Screenshot added",
    "image_deactivated": "Screenshot deactivated",
    "image_reactivated": "Screenshot reactivated",
  ]

  /// Readable text for any stored event type, including ones this app does not know (legacy history).
  public static func label(for raw: String) -> String {
    appWrittenLabels[raw] ?? raw.replacingOccurrences(of: "_", with: " ").capitalized
  }
}
