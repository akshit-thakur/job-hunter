import Foundation

/// Text for the menu bar item. The counts follow the dashboard: inactive and freelance applications are
/// left out, and "applied" means anything past saved, like the legacy menu-bar client's "N Applied".
enum MenuBarText {
  static func title(_ metrics: DashboardMetrics) -> String { "\(metrics.applied) Applied" }

  /// The same wording as the browser popup's statistics line.
  static func statsLine(_ metrics: DashboardMetrics) -> String {
    "\(metrics.active) active · \(metrics.weeklySubmitted)/\(metrics.weeklyTarget) this week · "
      + "\(metrics.interviewing) interviewing"
  }
}
