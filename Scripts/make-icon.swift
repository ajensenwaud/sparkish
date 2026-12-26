// Renders the Sparkish app icon into an .iconset directory: swift Scripts/make-icon.swift <out.iconset>
import AppKit

let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Sparkish.iconset")
try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

func render(size: Int) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    // macOS icon grid: 824/1024 body with ~185/1024 corner radius.
    let inset = s * 100 / 1024
    let body = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let path = NSBezierPath(roundedRect: body, xRadius: s * 185 / 1024, yRadius: s * 185 / 1024)
    NSGradient(colors: [
        NSColor(red: 0.08, green: 0.10, blue: 0.09, alpha: 1),
        NSColor(red: 0.13, green: 0.20, blue: 0.10, alpha: 1),
    ])!.draw(in: path, angle: -90)

    // Graph line suggesting live metrics.
    let line = NSBezierPath()
    let points: [(CGFloat, CGFloat)] = [(0.0, 0.30), (0.18, 0.34), (0.32, 0.28), (0.46, 0.45), (0.60, 0.38), (0.78, 0.58), (1.0, 0.52)]
    for (i, p) in points.enumerated() {
        let pt = NSPoint(x: body.minX + p.0 * body.width, y: body.minY + p.1 * body.height)
        if i == 0 { line.move(to: pt) } else { line.line(to: pt) }
    }
    line.lineWidth = s * 0.018
    line.lineCapStyle = .round
    line.lineJoinStyle = .round
    NSGraphicsContext.current?.saveGraphicsState()
    path.addClip()
    NSColor(red: 0.46, green: 0.73, blue: 0.0, alpha: 0.45).setStroke()
    line.stroke()
    NSGraphicsContext.current?.restoreGraphicsState()

    // Bolt.
    let config = NSImage.SymbolConfiguration(pointSize: s * 0.42, weight: .bold)
        .applying(.init(paletteColors: [NSColor(red: 0.55, green: 0.85, blue: 0.05, alpha: 1)]))
    if let bolt = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
        let b = bolt.size
        bolt.draw(in: NSRect(x: (s - b.width) / 2, y: (s - b.height) / 2, width: b.width, height: b.height))
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try render(size: base).write(to: output.appendingPathComponent("icon_\(base)x\(base).png"))
    try render(size: base * 2).write(to: output.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
