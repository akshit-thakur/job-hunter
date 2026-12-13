import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A screenshot chosen in a form but not saved yet. `url` is always a private temporary copy.
struct PendingScreenshot: Identifiable {
  let id = UUID()
  let url: URL
  let preview: NSImage
  var name: String { url.lastPathComponent }
}

/// Screenshots waiting for a form to be saved. Every file is copied into its own temporary folder first,
/// so removing one, cancelling the form or saving never touches the user's original file. The app
/// validates the copies again when the form is saved; this only filters out files that are not images.
@MainActor final class PendingScreenshots: ObservableObject {
  @Published private(set) var items = [PendingScreenshot]()
  @Published var error: String?
  private var saved = false
  /// Set once the form is gone; a capture finishing after that is removed instead of kept.
  private var discarded = false

  var urls: [URL] { items.map(\.url) }

  /// Copies the files off the main thread, so a large or slow file does not freeze the form. A file
  /// over the attachment size limit is refused here rather than when the form is saved.
  func add(files: [URL]) async {
    let copied = await Task.detached { files.filter(\.isFileURL).map(Self.copy) }.value
    var rejected = [String]()
    var tooLarge = [String]()
    for item in copied {
      switch item.outcome {
      case .copied(let copy, let data):
        if let preview = NSImage(data: data) {
          items.append(PendingScreenshot(url: copy, preview: preview))
        } else {
          AppState.removeTemporary(copy)
          rejected.append(item.name)
        }
      case .tooLarge: tooLarge.append(item.name)
      case .failed: rejected.append(item.name)
      }
    }
    var messages = [String]()
    if !rejected.isEmpty {
      messages.append("Not an image JobHunter can read: \(rejected.joined(separator: ", ")).")
    }
    if !tooLarge.isEmpty {
      messages.append("Larger than 10 MiB: \(tooLarge.joined(separator: ", ")).")
    }
    error = messages.isEmpty ? nil : messages.joined(separator: " ")
  }

  private enum CopyOutcome: Sendable {
    case copied(URL, Data)
    case tooLarge, failed
  }

  private nonisolated static func copy(_ file: URL) -> (name: String, outcome: CopyOutcome) {
    let name = file.lastPathComponent
    let scoped = file.startAccessingSecurityScopedResource()
    defer { if scoped { file.stopAccessingSecurityScopedResource() } }
    let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    guard size <= AttachmentService.maxBytes else { return (name, .tooLarge) }
    do {
      let copy = try CaptureService.temporaryFile(named: name)
      do {
        try FileManager.default.copyItem(at: file, to: copy)
        return (name, .copied(copy, try Data(contentsOf: copy)))
      } catch {
        AppState.removeTemporary(copy)  // also removes its private folder
        return (name, .failed)
      }
    } catch {
      return (name, .failed)
    }
  }

  /// Takes ownership of a file already in the temporary folder, such as a fresh capture.
  @discardableResult
  func append(_ temporaryFile: URL) -> Bool {
    guard !discarded, let preview = NSImage(contentsOf: temporaryFile) else {
      AppState.removeTemporary(temporaryFile)
      return false
    }
    items.append(PendingScreenshot(url: temporaryFile, preview: preview))
    return true
  }

  func remove(_ item: PendingScreenshot) {
    AppState.removeTemporary(item.url)
    items.removeAll { $0.id == item.id }
  }

  /// After a successful save the files belong to the store, which already removed the temporary copies.
  func markSaved() {
    saved = true
    items = []
  }

  /// Removes the temporary copies, unless the form was saved.
  func discardAll() {
    discarded = true
    guard !saved else { return }
    for item in items { AppState.removeTemporary(item.url) }
    items = []
  }
}

/// The "Screenshots" section of a form: thumbnails with Remove, a multi-file picker, and a hint that
/// files can be dropped on the form. `extra` adds controls such as a capture button.
struct PendingScreenshotsSection<Extra: View>: View {
  @ObservedObject var pending: PendingScreenshots
  @ViewBuilder var extra: () -> Extra
  @State private var choosing = false

  var body: some View {
    Section("Screenshots") {
      if !pending.items.isEmpty {
        ScrollView(.horizontal) {
          HStack(alignment: .top, spacing: 12) {
            ForEach(pending.items) { item in
              VStack(spacing: 4) {
                Image(nsImage: item.preview).resizable().scaledToFit().frame(height: 90)
                  .accessibilityLabel("Screenshot \(item.name)")
                Text(item.name).font(.caption).lineLimit(1).truncationMode(.middle)
                Button("Remove") { pending.remove(item) }.buttonStyle(.link).font(.caption)
              }
              .frame(width: 130)
            }
          }
        }
      }
      HStack {
        Button("Add Screenshots…", systemImage: "photo.on.rectangle") { choosing = true }
        extra()
      }
      Text("Or drop image files anywhere on this form.").font(.caption).foregroundStyle(.secondary)
      if let error = pending.error { Text(error).font(.caption).foregroundStyle(.red) }
    }
    .fileImporter(
      isPresented: $choosing, allowedContentTypes: [.png, .jpeg, .gif, .webP],
      allowsMultipleSelection: true
    ) { result in
      if case .success(let files) = result { Task { await pending.add(files: files) } }
    }
  }
}

extension PendingScreenshotsSection where Extra == EmptyView {
  init(pending: PendingScreenshots) {
    self.init(pending: pending) { EmptyView() }
  }
}

/// The warning shown when a save stopped because a likely duplicate exists.
struct DuplicateWarning: View {
  let existing: Application
  var body: some View {
    Label {
      Text(SaveOutcome.duplicateWarning(existing))
    } icon: {
      Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
    }
  }
}
