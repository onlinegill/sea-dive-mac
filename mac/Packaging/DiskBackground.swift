import AppKit

// Render both Finder resolutions without opening a window.
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let size = NSSize(width: 640, height: 344)
let ink = NSColor(srgbRed: 0.03, green: 0.19, blue: 0.20, alpha: 1)
let mint = NSColor(srgbRed: 0.78, green: 0.99, blue: 0.91, alpha: 1)

func center(_ text: String, y: CGFloat, font: NSFont, color: NSColor) {
    let label = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
    label.draw(at: NSPoint(x: ((size.width - label.size().width) / 2).rounded(), y: y))
}

for scale in [1, 2] {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale,
                                  pixelsHigh: Int(size.height) * scale, bitsPerSample: 8,
                                  samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    bitmap.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let rect = NSRect(origin: .zero, size: size)
    NSGradient(colors: [mint, .white, mint])!.draw(in: rect, angle: -45)
    center("SeaDive", y: 276, font: .systemFont(ofSize: 28, weight: .bold), color: ink)
    center("Drag SeaDive to Applications", y: 248,
           font: .systemFont(ofSize: 16, weight: .medium), color: ink.withAlphaComponent(0.8))

    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: 274, y: 154))
    arrow.line(to: NSPoint(x: 364, y: 154))
    arrow.move(to: NSPoint(x: 344, y: 174))
    arrow.line(to: NSPoint(x: 364, y: 154))
    arrow.line(to: NSPoint(x: 344, y: 134))
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.lineWidth = 6
    NSColor(srgbRed: 0.03, green: 0.56, blue: 0.45, alpha: 1).setStroke()
    arrow.stroke()
    NSGraphicsContext.restoreGraphicsState()
    let file = output.appendingPathComponent(scale == 1 ? "background.png" : "background@2x.png")
    try bitmap.representation(using: .png, properties: [:])!.write(to: file)
}
