import AppKit

/// Menu bar glyph matching the app icon: a calendar outline with "cg". A template image, so macOS
/// tints it for light and dark menu bars. Drawn on a 24 unit grid scaled to 18 points.
public func statusIcon(description: String) -> NSImage {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
        guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
        ctx.scaleBy(x: 0.75, y: 0.75)
        NSColor.black.set()
        let body = NSBezierPath(roundedRect: NSRect(x: 3, y: 4.5, width: 18, height: 16), xRadius: 3.2, yRadius: 3.2)
        body.lineWidth = 1.8
        body.stroke()
        let rings = NSBezierPath()
        rings.move(to: NSPoint(x: 8, y: 2.5)); rings.line(to: NSPoint(x: 8, y: 6.5))
        rings.move(to: NSPoint(x: 16, y: 2.5)); rings.line(to: NSPoint(x: 16, y: 6.5))
        rings.lineWidth = 1.8
        rings.lineCapStyle = .round
        rings.stroke()
        let base = NSFont.systemFont(ofSize: 8.6, weight: .heavy)
        let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 8.6) } ?? base
        let text = NSAttributedString(string: "cg", attributes: [.font: font, .foregroundColor: NSColor.black])
        let size = text.size()
        // Baseline at y 17.6, centred on x 12.
        text.draw(at: NSPoint(x: 12 - size.width / 2, y: 17.6 - font.ascender))
        return true
    }
    image.isTemplate = true
    image.accessibilityDescription = description
    return image
}
