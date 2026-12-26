// Draws the cal-gate app icon (design E, "cg" monogram calendar) at every macOS icon size and
// writes an .iconset folder. make-icon.sh turns it into AppIcon.icns.
// Coordinates follow a 1024 point canvas with the origin at the top left.
import AppKit

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func drawIcon(in ctx: CGContext, scale: CGFloat) {
    // Background tile with the macOS icon grid margin (100 of 1024).
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGradient(starting: color(0x3A3A3F), ending: color(0x121214))!.draw(in: tile, angle: 90)

    // Calendar page with a soft shadow.
    let pageRect = NSRect(x: 232, y: 262, width: 560, height: 520)
    let page = NSBezierPath(roundedRect: pageRect, xRadius: 84, yRadius: 84)
    ctx.saveGState()
    // Shadow offset and blur are in device pixels and y up, unaffected by the flipped, scaled CTM.
    ctx.setShadow(offset: CGSize(width: 0, height: -14 * scale), blur: 36 * scale, color: NSColor.black.withAlphaComponent(0.28).cgColor)
    NSColor.white.setFill(); page.fill()
    ctx.restoreGState()

    // Red header band, clipped to the page.
    ctx.saveGState()
    page.addClip()
    color(0xFF3B30).setFill()
    NSRect(x: 232, y: 262, width: 560, height: 130).fill()
    ctx.restoreGState()

    // "cg" in the rounded heavy system font, centred on x 512 with its baseline at y 680.
    let base = NSFont.systemFont(ofSize: 300, weight: .heavy)
    let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 300) } ?? base
    let text = NSAttributedString(string: "cg", attributes: [.font: font, .foregroundColor: color(0x1C1C1E), .kern: -8])
    let width = text.size().width
    let line = CTLineCreateWithAttributedString(text)
    ctx.saveGState()
    ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    ctx.textPosition = CGPoint(x: 512 - width / 2, y: 680)
    CTLineDraw(line, ctx)
    ctx.restoreGState()
}

func render(pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let gc = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = gc
    let ctx = gc.cgContext
    let scale = CGFloat(pixels) / 1024
    // Flip to a top left origin so the coordinates match the design.
    ctx.translateBy(x: 0, y: CGFloat(pixels))
    ctx.scaleBy(x: scale, y: -scale)
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
    drawIcon(in: ctx, scale: scale)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try render(pixels: size).write(to: out.appendingPathComponent("icon_\(size)x\(size).png"))
    try render(pixels: size * 2).write(to: out.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
