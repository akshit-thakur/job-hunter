import SwiftUI

/// A status shown as text on a tinted capsule. The text carries the meaning, so colour is never the only cue.
struct StatusBadge: View {
  let status: ApplicationStatus

  private var tint: Color {
    switch status {
    case .saved: .gray
    case .applied: .blue
    case .hrScreen, .techRound, .finalRound: .orange
    case .offer: .green
    case .rejected: .red
    case .withdrawn, .closed: .secondary
    }
  }

  var body: some View {
    Text(status.label)
      .font(.caption.weight(.medium))
      .padding(.horizontal, 8).padding(.vertical, 2)
      .foregroundStyle(tint)
      .background(tint.opacity(0.15), in: Capsule())
      .accessibilityLabel("Status: \(status.label)")
  }
}
