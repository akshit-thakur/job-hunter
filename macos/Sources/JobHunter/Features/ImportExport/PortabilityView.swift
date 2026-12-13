import SwiftUI

struct PortabilityView: View {
  @EnvironmentObject var state: AppState
  @State private var review = false

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("Import / Export").font(.largeTitle.bold())
      Text("Reviewed imports keep existing populated fields unless you approve replacing them.")
        .foregroundStyle(.secondary)
      HStack {
        Button("Export CSV…") { state.exportCSV() }
        Button("Review CSV / JSON Import…") { review = true }
      }
      Text("CSV export covers application fields only. It does not include screenshots or history.")
        .font(.caption).foregroundStyle(.secondary)
      Divider()
      Text("Backup").font(.title2.bold())
      Text(
        "A backup holds the database, activity history and screenshots, and is verified after it is written."
      )
      .foregroundStyle(.secondary)
      HStack {
        Button("Create Backup…") { state.createBackup() }
        Button("Restore Backup…") { state.restoreBackup() }
      }
      Spacer()
    }.padding()
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .navigationTitle("Import / Export")
      .sheet(isPresented: $review) { ImportReviewView(state: state) }
  }
}
