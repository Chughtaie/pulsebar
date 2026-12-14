// Draws the PulseBar app icon with CoreGraphics and writes an .iconset directory.
// Usage: swift Scripts/make_icon.swift <out.iconset>   (then: iconutil -c icns <out.iconset>)
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset")
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func draw(_ px: Int) -> Data? {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let g = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = g
    let ctx = g.cgContext
    let s = CGFloat(px)
    let inset = s * 0.1
    let rect = CGRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let shape = CGPath(roundedRect: rect, cornerWidth: rect.width * 0.225, cornerHeight: rect.width * 0.225, transform: nil)
    ctx.addPath(shape); ctx.clip()
    let colors = [CGColor(red: 0.10, green: 0.13, blue: 0.24, alpha: 1), CGColor(red: 0.05, green: 0.42, blue: 0.62, alpha: 1)] as CFArray
    if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: rect.minX, y: rect.minY), end: CGPoint(x: rect.maxX, y: rect.maxY), options: [])
    }
    // Pulse line
    let pts: [(CGFloat, CGFloat)] = [(0.10, 0.50), (0.30, 0.50), (0.38, 0.66), (0.48, 0.24), (0.58, 0.78), (0.66, 0.50), (0.90, 0.50)]
    ctx.setLineWidth(s * 0.055); ctx.setLineCap(.round); ctx.setLineJoin(.round)
    ctx.setStrokeColor(CGColor(red: 0.36, green: 0.95, blue: 0.72, alpha: 1))
    ctx.beginPath()
    for (i, p) in pts.enumerated() {
        let q = CGPoint(x: rect.minX + p.0 * rect.width, y: rect.minY + p.1 * rect.height)
        if i == 0 { ctx.move(to: q) } else { ctx.addLine(to: q) }
    }
    ctx.strokePath()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                   ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try draw(px)?.write(to: out.appendingPathComponent("icon_\(name).png"))
}
