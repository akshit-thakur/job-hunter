import SwiftUI

struct DashboardView: View {
  @EnvironmentObject var state: AppState
  private var metrics: DashboardMetrics { state.metrics }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 22) {
        Text("Dashboard").font(.largeTitle.bold())
        weekly
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
          Metric(title: "Total", value: metrics.total, color: .indigo)
          Metric(title: "Active", value: metrics.active, color: .green)
          Metric(title: "Applied", value: metrics.applied, color: .blue)
          Metric(title: "Interviewing", value: metrics.interviewing, color: .orange)
          Metric(title: "Rejected", value: metrics.rejected, color: .red)
          Metric(title: "Closed", value: metrics.closed, color: .teal)
        }
        Text("Totals leave out inactive and freelance applications.")
          .font(.caption).foregroundStyle(.secondary)
        LazyVGrid(
          columns: [GridItem(.adaptive(minimum: 260), spacing: 12, alignment: .top)],
          alignment: .leading
        ) {
          Breakdown(title: "Status", rows: metrics.statusBreakdown) {
            ApplicationStatus(rawValue: $0)?.label ?? $0
          }
          Breakdown(title: "Source", rows: metrics.sourceBreakdown) {
            ApplicationSource(rawValue: $0)?.label ?? $0
          }
          Breakdown(title: "Work mode", rows: metrics.workModeBreakdown) {
            WorkMode(rawValue: $0)?.label ?? $0
          }
          // Locations are shown as typed; capitalising would turn "NYC" into "Nyc".
          Breakdown(title: "Location", rows: metrics.locationBreakdown) { $0 }
        }
        recent
      }.padding()
    }
    .navigationTitle("Dashboard")
    .task { await state.reload() }
  }

  private var weekly: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("\(metrics.weeklySubmitted) of \(metrics.weeklyTarget) applications this week")
        .font(.headline)
      ProgressView(
        value: Double(min(metrics.weeklySubmitted, metrics.weeklyTarget)),
        total: Double(max(metrics.weeklyTarget, 1)))
      Text(
        "\(metrics.remainingThisWeek) to go · week of \(metrics.weekStart) to \(metrics.weekEnd)"
      )
      .font(.caption).foregroundStyle(.secondary)
    }
    .padding().background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    .accessibilityElement(children: .combine)
  }

  private var recent: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("Recently updated, still open").font(.headline)
      if metrics.recent.isEmpty {
        Text("Nothing open yet.").foregroundStyle(.secondary)
      }
      ForEach(metrics.recent) { application in
        Button {
          state.reveal(application.id)
        } label: {
          HStack {
            VStack(alignment: .leading) {
              Text(application.roleTitle).font(.subheadline.weight(.medium))
              Text(application.company).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            StatusBadge(status: application.status)
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show \(application.company) — \(application.roleTitle) in Applications")
        Divider()
      }
    }
  }
}

private struct Metric: View {
  let title: String
  let value: Int
  let color: Color

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title.uppercased()).font(.caption).foregroundStyle(.secondary)
      Text("\(value)").font(.title.bold())
    }
    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
    .overlay(alignment: .leading) { Rectangle().fill(color).frame(width: 4) }
    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    .clipShape(RoundedRectangle(cornerRadius: 8))
    .accessibilityElement(children: .combine)
  }
}

private struct Breakdown: View {
  let title: String
  let rows: [CountRow]
  let label: (String) -> String

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title).font(.headline)
      if rows.isEmpty { Text("No data").foregroundStyle(.secondary) }
      let largest = Double(rows.map(\.count).max() ?? 1)
      ForEach(rows.prefix(12)) { row in
        VStack(alignment: .leading, spacing: 2) {
          HStack {
            Text(label(row.label))
            Spacer()
            Text("\(row.count)").monospacedDigit()
          }
          ProgressView(value: Double(row.count), total: largest).tint(.accentColor)
        }
        .accessibilityElement(children: .combine)
      }
    }
    .padding().frame(maxWidth: .infinity, alignment: .leading)
    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
  }
}
