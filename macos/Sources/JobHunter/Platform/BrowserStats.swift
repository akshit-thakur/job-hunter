import Foundation

/// A few counts the browser popup can show. The app writes them after each reload; the browser helper
/// only reads this file, so the helper never needs to open the database.
struct BrowserStats: Codable, Equatable {
  static let fileName = "browser-stats.json"

  let active: Int
  let interviewing: Int
  let total: Int
  let weeklySubmitted: Int
  let weeklyTarget: Int
  let updatedAt: String

  init(_ metrics: DashboardMetrics, at time: String = Timestamp.now()) {
    active = metrics.active
    interviewing = metrics.interviewing
    total = metrics.total
    weeklySubmitted = metrics.weeklySubmitted
    weeklyTarget = metrics.weeklyTarget
    updatedAt = time
  }

  static func write(_ metrics: DashboardMetrics, to paths: AppPaths) {
    guard let data = try? JSONEncoder().encode(BrowserStats(metrics)) else { return }
    try? FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
    try? data.write(to: paths.root.appendingPathComponent(fileName), options: .atomic)
  }
}
