// Renders Resources/AppIcon.icns from the four provider logos in Resources/logos.
// Run from the project root: `swift tools/make_icon.swift`
import AppKit

let logos = Dictionary(uniqueKeysWithValues: ["chatgpt", "claude", "gemini", "grok"].map {
    ($0, NSImage(contentsOfFile: "Resources/logos/\($0).png")!)
})
let dir = URL(fileURLWithPath: "build/AppIcon.iconset")
try? FileManager.default.removeItem(at: dir)
try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

/// Draws `img` cropped to its central `keep` fraction, filling `rect`, clipped to a rounded tile.
func tile(_ img: NSImage, in rect: NSRect, radius: CGFloat, keep: CGFloat, background: NSColor?, scale: CGFloat = 1) {
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).addClip()
    if let background { background.setFill(); rect.fill() }
    let w = img.size.width, h = img.size.height
    let src = NSRect(x: w * (1 - keep) / 2, y: h * (1 - keep) / 2, width: w * keep, height: h * keep)
    let dst = rect.insetBy(dx: rect.width * (1 - scale) / 2, dy: rect.height * (1 - scale) / 2)
    img.draw(in: dst, from: src, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
    NSGraphicsContext.restoreGraphicsState()
}

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    let base = NSRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8) // macOS icon grid
    NSGradient(colors: [NSColor(srgbRed: 0.17, green: 0.18, blue: 0.22, alpha: 1), NSColor(srgbRed: 0.07, green: 0.07, blue: 0.09, alpha: 1)])!
        .draw(in: NSBezierPath(roundedRect: base, xRadius: s * 0.18, yRadius: s * 0.18), angle: -90)
    let pad = s * 0.055, gap = s * 0.04
    let t = (base.width - 2 * pad - gap) / 2, r = t * 0.24
    let x0 = base.minX + pad, x1 = x0 + t + gap, yTop = base.minY + pad + t + gap, yBot = base.minY + pad
    tile(logos["chatgpt"]!, in: NSRect(x: x0, y: yTop, width: t, height: t), radius: r, keep: 0.80, background: .white)
    tile(logos["claude"]!, in: NSRect(x: x1, y: yTop, width: t, height: t), radius: r, keep: 0.80, background: nil)
    tile(logos["gemini"]!, in: NSRect(x: x0, y: yBot, width: t, height: t), radius: r, keep: 1.0,
         background: .white, scale: 0.72)
    tile(logos["grok"]!, in: NSRect(x: x1, y: yBot, width: t, height: t), radius: r, keep: 0.86, background: .black)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for px in [16, 32, 128, 256, 512] {
    try! render(px).write(to: dir.appendingPathComponent("icon_\(px)x\(px).png"))
    try! render(px * 2).write(to: dir.appendingPathComponent("icon_\(px)x\(px)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", dir.path, "-o", "Resources/AppIcon.icns"]
try! p.run(); p.waitUntilExit()
print("icon:", p.terminationStatus == 0 ? "ok" : "failed")
