import XCTest

@testable import JobHunter

final class AttachmentTests: XCTestCase {
  private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0])

  private func service() throws -> (AttachmentService, URL) {
    let root = try makeTempDirectory()
    return (try AttachmentService(root: root.appendingPathComponent("Attachments")), root)
  }

  func testRecognisesAllSupportedFormatsByContent() {
    XCTAssertEqual(ImageKind(header: png)?.mimeType, "image/png")
    XCTAssertEqual(ImageKind(header: Data([0xFF, 0xD8, 0xFF, 0xE0]))?.mimeType, "image/jpeg")
    XCTAssertEqual(ImageKind(header: Data("GIF89a....".utf8))?.mimeType, "image/gif")
    XCTAssertEqual(ImageKind(header: Data("GIF87a....".utf8))?.mimeType, "image/gif")
    XCTAssertEqual(ImageKind(header: Data("RIFF\0\0\0\0WEBPVP8 ".utf8))?.mimeType, "image/webp")
    XCTAssertNil(ImageKind(header: Data("RIFF\0\0\0\0WAVEfmt ".utf8)))
    XCTAssertNil(ImageKind(header: Data("hello world, not an image".utf8)))
    XCTAssertNil(ImageKind(header: Data()))
  }

  func testStageStoresFileWithHashAndRelativePath() throws {
    let (service, root) = try service()
    let source = root.appendingPathComponent("My Shot.png")
    try png.write(to: source)
    let image = try service.stage(source, applicationID: 42)
    XCTAssertTrue(image.storedPath.hasPrefix("42/"))
    XCTAssertTrue(image.storedPath.hasSuffix(".png"))
    XCTAssertEqual(image.originalFilename, "My Shot.png")
    XCTAssertEqual(image.sizeBytes, png.count)
    XCTAssertEqual(image.sha256, Checksum.sha256(png))
    XCTAssertEqual(try Data(contentsOf: service.url(for: image)), png)
  }

  func testTextFileRenamedToPNGIsRejected() throws {
    let (service, root) = try service()
    let source = root.appendingPathComponent("fake.png")
    try Data("not really an image".utf8).write(to: source)
    XCTAssertThrowsError(try service.stage(source, applicationID: 1)) { error in
      XCTAssertEqual(error as? AttachmentService.AttachmentError, .unsupported)
    }
  }

  func testRealImageWithWrongExtensionIsAcceptedAndTypedFromContent() throws {
    let (service, root) = try service()
    let source = root.appendingPathComponent("screenshot.dat")
    try png.write(to: source)
    let image = try service.stage(source, applicationID: 1)
    XCTAssertEqual(image.contentType, "image/png")
    XCTAssertTrue(image.storedPath.hasSuffix(".png"))
  }

  func testOversizeFileIsRejectedWithoutBeingStored() throws {
    let (service, root) = try service()
    let source = root.appendingPathComponent("big.png")
    var data = png
    data.append(Data(count: AttachmentService.maxBytes))
    try data.write(to: source)
    XCTAssertThrowsError(try service.stage(source, applicationID: 1)) { error in
      XCTAssertEqual(error as? AttachmentService.AttachmentError, .tooLarge)
    }
    let stored = try? FileManager.default.contentsOfDirectory(atPath: service.root.path)
    XCTAssertEqual(stored ?? [], [])
  }

  func testDiscardRemovesOnlyTheStagedFile() throws {
    let (service, root) = try service()
    let source = root.appendingPathComponent("a.png")
    try png.write(to: source)
    let image = try service.stage(source, applicationID: 1)
    service.discardStaged(image)
    XCTAssertFalse(FileManager.default.fileExists(atPath: service.url(for: image).path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
  }
}
