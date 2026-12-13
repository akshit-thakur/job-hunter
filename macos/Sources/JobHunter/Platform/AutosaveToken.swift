import Foundation
import Security

/// A secret shared with the browser helper through the data folder, so that only links the helper
/// built can save without review. Without it, any web page allowed to open `jobhunter://` links once
/// could create applications silently. A link without the right token opens Quick Add instead.
enum AutosaveToken {
  static let fileName = "autosave-token"

  /// The token in `root`, created (owner-only) on first use.
  static func current(in root: URL) -> String? {
    let file = root.appendingPathComponent(fileName)
    if let stored = read(file) { return stored }
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
      return nil
    }
    let token = bytes.map { String(format: "%02x", $0) }.joined()
    do {
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      try Data(token.utf8).write(to: file, options: .atomic)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    } catch { return nil }
    return token
  }

  /// The token already in `root`, never creating one (or the folder): a link can arrive while the
  /// data folder is missing, and nothing may be created in its place.
  static func stored(in root: URL) -> String? { read(root.appendingPathComponent(fileName)) }

  /// Only reads. The token is created when a store opens (`AppState.openStore`).
  static func matches(_ candidate: String?, in root: URL) -> Bool {
    guard let candidate, !candidate.isEmpty, let token = stored(in: root) else { return false }
    // Constant time, so the comparison does not leak how much of a guess was right.
    let a = Array(candidate.utf8)
    let b = Array(token.utf8)
    guard a.count == b.count else { return false }
    return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
  }

  private static func read(_ file: URL) -> String? {
    guard let data = try? Data(contentsOf: file),
      let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
      text.count == 64, text.allSatisfy(\.isHexDigit)
    else { return nil }
    return text
  }
}
