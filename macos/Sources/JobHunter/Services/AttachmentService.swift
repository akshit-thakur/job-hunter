import Foundation

/// Recognised screenshot formats, identified by their leading bytes rather than the file extension.
public enum ImageKind: Sendable {
  case png, jpeg, gif, webp

  public init?(header data: Data) {
    let bytes = [UInt8](data.prefix(12))
    if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
      self = .png
    } else if bytes.starts(with: [0xFF, 0xD8, 0xFF]) {
      self = .jpeg
    } else if bytes.starts(with: Array("GIF87a".utf8)) || bytes.starts(with: Array("GIF89a".utf8)) {
      self = .gif
    } else if bytes.count >= 12, bytes.starts(with: Array("RIFF".utf8)),
      Array(bytes[8..<12]) == Array("WEBP".utf8)
    {
      self = .webp
    } else {
      return nil
    }
  }

  public var fileExtension: String {
    switch self {
    case .png: "png"
    case .jpeg: "jpg"
    case .gif: "gif"
    case .webp: "webp"
    }
  }

  public var mimeType: String {
    switch self {
    case .png: "image/png"
    case .jpeg: "image/jpeg"
    case .gif: "image/gif"
    case .webp: "image/webp"
    }
  }
}

public struct AttachmentService: Sendable {
  public static let maxBytes = 10 * 1024 * 1024
  public let root: URL

  public init(root: URL) throws {
    self.root = root
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  /// Validates the file, then copies it into managed storage under the application's own folder.
  public func stage(_ source: URL, applicationID: Int64) throws -> ApplicationImage {
    try stage(source, folder: String(applicationID), applicationID: applicationID)
  }

  /// Stages into `folder`, for files that arrive before their application exists (quick capture). The
  /// size is checked before the file is read, and the format is decided from the file's bytes. The
  /// returned image has `id == 0`; the database assigns the real id when it stores the row.
  public func stage(_ source: URL, folder: String, applicationID: Int64 = 0) throws
    -> ApplicationImage
  {
    let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    guard size <= Self.maxBytes else { throw AttachmentError.tooLarge }
    let data = try Data(contentsOf: source)
    guard data.count <= Self.maxBytes else { throw AttachmentError.tooLarge }
    guard let kind = ImageKind(header: data) else { throw AttachmentError.unsupported }

    let filename = "\(UUID().uuidString).\(kind.fileExtension)"
    let directory = root.appendingPathComponent(folder, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try data.write(to: directory.appendingPathComponent(filename), options: .atomic)
    return ApplicationImage(
      id: 0, applicationID: applicationID, storedPath: "\(folder)/\(filename)",
      originalFilename: source.lastPathComponent, contentType: kind.mimeType,
      sizeBytes: data.count, caption: nil, sha256: Checksum.sha256(data),
      createdAt: Timestamp.now(), inactiveAt: nil)
  }

  public func url(for image: ApplicationImage) -> URL {
    root.appendingPathComponent(image.storedPath)
  }

  /// A stored path stays inside the attachments folder: relative, no `..`, no empty components. A
  /// legacy or restored database could otherwise point anywhere on disk.
  public static func isConfined(storedPath: String) -> Bool {
    let parts = storedPath.split(separator: "/", omittingEmptySubsequences: false)
    return !storedPath.isEmpty && !storedPath.hasPrefix("/") && !parts.contains("..")
      && !parts.contains("") && !parts.contains(".")
  }

  /// Removes a staged file whose database row was never committed. Never call this for a stored image.
  public func discardStaged(_ image: ApplicationImage) {
    try? FileManager.default.removeItem(at: url(for: image))
  }

  public enum AttachmentError: LocalizedError {
    case tooLarge, unsupported
    public var errorDescription: String? {
      switch self {
      case .tooLarge: "Images must be 10 MiB or smaller."
      case .unsupported: "Supported formats are PNG, JPEG, GIF and WebP."
      }
    }
  }
}
