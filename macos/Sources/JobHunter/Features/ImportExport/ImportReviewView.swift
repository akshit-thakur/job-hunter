import SwiftUI

struct ImportReviewView: View {
  @Environment(\.dismiss) var dismiss
  @StateObject private var coordinator: ImportCoordinator

  init(state: AppState) {
    _coordinator = StateObject(wrappedValue: ImportCoordinator(state: state))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("Review Import").font(.title.bold())
        Spacer()
        Button("Choose File…") { coordinator.chooseFile() }.disabled(coordinator.isWorking)
      }
      if let name = coordinator.fileName {
        Text(
          "\(name): \(coordinator.count(.create)) new, \(coordinator.count(.update)) updates, "
            + "\(coordinator.count(.unchanged)) unchanged, \(coordinator.count(.blocked)) blocked"
        ).foregroundStyle(.secondary)
      } else if coordinator.report == nil {
        Text("Choose a CSV or JSON file. Nothing is saved until you commit.")
          .foregroundStyle(.secondary)
      }
      List {
        ForEach($coordinator.candidates) { $candidate in ImportCandidateRow(candidate: $candidate) }
      }
      if let report = coordinator.report {
        VStack(alignment: .leading) {
          Text(
            "Imported: \(report.created) created, \(report.updated) updated, "
              + "\(report.skipped) skipped, \(report.errors) errors."
          ).font(.headline)
          if let backup = coordinator.backupLocation {
            Text("A verified backup was made first: \(backup.path)").font(.caption)
              .foregroundStyle(.secondary).textSelection(.enabled)
          }
        }
      }
      if let error = coordinator.error {
        Text(error).foregroundStyle(.red).textSelection(.enabled)
      }
      HStack {
        if coordinator.isWorking { ProgressView().controlSize(.small) }
        Spacer()
        Button(coordinator.report == nil ? "Cancel" : "Close") { dismiss() }
        Button("Commit \(coordinator.committableCount) Approved") { coordinator.commit() }
          .keyboardShortcut(.defaultAction).disabled(!coordinator.canCommit)
      }
    }.padding().frame(minWidth: 760, minHeight: 520)
  }
}

private struct ImportCandidateRow: View {
  @Binding var candidate: ImportCandidate

  private var title: String {
    let record = candidate.record.application
    let name = [record.company, record.roleTitle].filter { !$0.isEmpty }.joined(separator: " — ")
    return name.isEmpty ? "Row \(candidate.record.rowNumber)" : name
  }

  private var kindLabel: String {
    switch candidate.kind {
    case .create: "New"
    case .update: "Update"
    case .unchanged: "Unchanged"
    case .blocked: "Blocked"
    }
  }

  var body: some View {
    HStack(alignment: .top) {
      Toggle("Include row \(candidate.record.rowNumber)", isOn: $candidate.selected)
        .labelsHidden().disabled(!candidate.isSelectable)
      VStack(alignment: .leading, spacing: 4) {
        Text("\(kindLabel): \(title)").font(.headline)
        if let issue = candidate.issue {
          Text(issue).foregroundStyle(.red)
        } else if candidate.kind == .create {
          let record = candidate.record
          Text(
            "New record · \(record.application.status.label) · "
              + "\(record.application.source.label)"
              + (record.inferred[.source].map { " (\($0.lowercased()))" } ?? "")
              + (record.application.inactiveAt != nil ? " · created inactive" : "")
          ).font(.caption).foregroundStyle(.secondary)
        } else if candidate.kind == .unchanged {
          Text("Matches an existing application exactly.").font(.caption)
            .foregroundStyle(.secondary)
        }
        ForEach(candidate.changes) { change in
          HStack {
            Text(
              "\(change.field.label): \(change.old.map { shown(change.field, $0) } ?? "empty") → "
                + shown(change.field, change.new)
                + (change.note.map { " (\($0.lowercased()))" } ?? "")
            ).font(.caption).lineLimit(3)
            if change.needsApproval {
              Toggle("Replace", isOn: replaceBinding(change.field)).toggleStyle(.checkbox)
                .font(.caption)
            }
          }
        }
      }
    }
  }

  /// Changes hold stored values ("hr_screen"); show the names used everywhere else ("HR Screen").
  private func shown(_ field: ImportField, _ raw: String) -> String {
    switch field {
    case .status: ApplicationStatus(rawValue: raw)?.label ?? raw
    case .source: ApplicationSource(rawValue: raw)?.label ?? raw
    case .workMode: WorkMode(rawValue: raw)?.label ?? raw
    case .salaryMin, .salaryMax: Double(raw).map { $0.formatted() } ?? raw
    default: raw
    }
  }

  private func replaceBinding(_ field: ImportField) -> Binding<Bool> {
    Binding(
      get: { candidate.replaceFields.contains(field) },
      set: { replace in
        if replace {
          candidate.replaceFields.insert(field)
        } else {
          candidate.replaceFields.remove(field)
        }
      })
  }
}
