import SwiftUI

struct ActivityEntryView: View {
  @Environment(\.dismiss) private var dismiss
  let onSave: (String, String?) async -> String?
  @State private var type = ActivityType.noteAdded
  @State private var note = ""
  @State private var error: String?
  @State private var saving = false

  var body: some View {
    Form {
      Picker("Activity", selection: $type) {
        ForEach(ActivityType.allCases, id: \.self) { Text($0.label).tag($0) }
      }
      TextField("Note", text: $note, axis: .vertical).lineLimit(3...8)
      if let error { Text(error).foregroundStyle(.red) }
      HStack {
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        Button("Add Activity") {
          saving = true
          Task {
            let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
            error = await onSave(type.rawValue, trimmed.isEmpty ? nil : trimmed)
            saving = false
            if error == nil { dismiss() }
          }
        }.keyboardShortcut(.defaultAction).disabled(saving)
      }
    }.formStyle(.grouped).padding().frame(width: 440)
  }
}
