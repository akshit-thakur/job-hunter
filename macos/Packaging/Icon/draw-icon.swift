// Draws the JobHunter app icon (white briefcase with a green check on indigo) into an .iconset folder,
// and optionally the browser extension's PNG icons into a second folder.
// Run through Packaging/Icon/make-icon.sh, which turns the set into Packaging/AppIcon.icns.
import AppKit

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
  CGColor(
    srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
    blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// Draws on a 1024-point canvas; `render` scales it to each pixel size so every size stays sharp.
func drawIcon(_ ctx: CGContext) {
  // macOS icon grid: an 824-point body centred in 1024 with a soft shadow.
  let body = CGRect(x: 100, y: 100, width: 824, height: 824)
  let shape = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
  ctx.saveGState()
  ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x000000, 0.35))
  ctx.addPath(shape)
  ctx.setFillColor(color(0x1E1B4B))
  ctx.fillPath()
  ctx.restoreGState()

  ctx.saveGState()
  ctx.addPath(shape)
  ctx.clip()
  let gradient = CGGradient(
    colorsSpace: nil, colors: [color(0x4F46E5), color(0x1E1B4B)] as CFArray, locations: [0, 1])!
  ctx.drawLinearGradient(
    gradient, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
  ctx.restoreGState()

  // Briefcase: handle, body, seam and clasp.
  let width: CGFloat = 470
  let height = width * 0.68
  let center = CGPoint(x: 512, y: 500)
  let caseRect = CGRect(
    x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
  let handleWidth = width * 0.36
  let handleHeight = height * 0.26
  let handle = CGRect(
    x: center.x - handleWidth / 2, y: caseRect.maxY - handleHeight * 0.35, width: handleWidth,
    height: handleHeight)
  ctx.addPath(
    CGPath(
      roundedRect: handle, cornerWidth: handleHeight * 0.45, cornerHeight: handleHeight * 0.45,
      transform: nil))
  ctx.setStrokeColor(color(0xFFFFFF))
  ctx.setLineWidth(width * 0.055)
  ctx.strokePath()
  ctx.addPath(
    CGPath(
      roundedRect: caseRect, cornerWidth: width * 0.1, cornerHeight: width * 0.1, transform: nil))
  ctx.setFillColor(color(0xFFFFFF))
  ctx.fillPath()
  ctx.setFillColor(color(0x312E81))
  ctx.fill(
    CGRect(x: caseRect.minX, y: center.y + height * 0.08, width: width, height: width * 0.03))
  let clasp = CGRect(
    x: center.x - width * 0.07, y: center.y + height * 0.02, width: width * 0.14,
    height: width * 0.1)
  ctx.addPath(
    CGPath(
      roundedRect: clasp, cornerWidth: width * 0.02, cornerHeight: width * 0.02, transform: nil))
  ctx.fillPath()

  // Check badge.
  ctx.setFillColor(color(0x22C55E))
  ctx.fillEllipse(in: CGRect(x: 610, y: 210, width: 230, height: 230))
  ctx.setStrokeColor(color(0xFFFFFF))
  ctx.setLineWidth(30)
  ctx.setLineCap(.round)
  ctx.setLineJoin(.round)
  ctx.move(to: CGPoint(x: 668, y: 325))
  ctx.addLine(to: CGPoint(x: 712, y: 280))
  ctx.addLine(to: CGPoint(x: 790, y: 370))
  ctx.strokePath()
}

func render(pixels: Int, to url: URL) throws {
  let ctx = CGContext(
    data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpace(name: CGColorSpace.sRGB)!,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  ctx.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
  drawIcon(ctx)
  let png = NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(
    using: .png, properties: [:])!
  try png.write(to: url)
}

let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
  try render(pixels: points, to: folder.appendingPathComponent("icon_\(points)x\(points).png"))
  try render(
    pixels: points * 2, to: folder.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
if CommandLine.arguments.count > 2 {
  let icons = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
  try FileManager.default.createDirectory(at: icons, withIntermediateDirectories: true)
  for pixels in [16, 32, 48, 64, 96, 128] {
    try render(pixels: pixels, to: icons.appendingPathComponent("icon-\(pixels).png"))
  }
}
