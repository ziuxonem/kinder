// Renders Resources/AppIcon.icns. Run from the project folder:
//   swiftc -module-cache-path "$HOME/may/app/swift-module-cache" scripts/make_icon.swift -o /tmp/make_icon && /tmp/make_icon
import AppKit

// "Zwei Kinder": Kinder's two panes drawn as two children's faces. Kinder is a play on Finder and
// German for "children"; the plural fits the two panes.
func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    func rgb(_ hex: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    // macOS icon grid: ~10% margin, continuous-corner rounded square.
    let rect = NSRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8)
    let body = NSBezierPath(roundedRect: rect, xRadius: s * 0.18, yRadius: s * 0.18)
    NSGraphicsContext.current?.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
    shadow.shadowOffset = NSSize(width: 0, height: -s * 0.01)
    shadow.shadowBlurRadius = s * 0.02
    shadow.set()
    NSColor.black.setFill(); body.fill()
    NSGraphicsContext.current?.restoreGraphicsState()
    NSGradient(colors: [rgb(0xFFD45A), rgb(0xFFB72E)])!.draw(in: body, angle: -90)

    // The artwork is drawn on a 120×120 grid (y down) mapped onto the icon body.
    let t = NSAffineTransform()
    t.translateX(by: s * 0.1, yBy: s * 0.9)
    t.scaleX(by: s * 0.8 / 120, yBy: -s * 0.8 / 120)
    t.concat()
    let ink = rgb(0x2B2B2B)

    // Window: left pane coral, right pane blue, dark outline and divider.
    let window = NSRect(x: 18, y: 30, width: 84, height: 64)
    let frame = NSBezierPath(roundedRect: window, xRadius: 10, yRadius: 10)
    rgb(0x4FA3F7).setFill(); frame.fill()
    NSGraphicsContext.current?.saveGraphicsState()
    NSBezierPath(rect: NSRect(x: 18, y: 30, width: 42, height: 64)).addClip()
    rgb(0xFF7A59).setFill(); frame.fill()
    NSGraphicsContext.current?.restoreGraphicsState()
    ink.setStroke()
    frame.lineWidth = 4; frame.stroke()
    let divider = NSBezierPath()
    divider.move(to: NSPoint(x: 60, y: 30)); divider.line(to: NSPoint(x: 60, y: 94))
    divider.lineWidth = 4; divider.stroke()

    // Each pane is a child: a hair curl on top, two eyes, a smile.
    for dx: CGFloat in [0, 42] {
        let curl = NSBezierPath()
        curl.move(to: NSPoint(x: 36 + dx, y: 30))
        curl.curve(to: NSPoint(x: 46 + dx, y: 22), controlPoint1: NSPoint(x: 37 + dx, y: 23), controlPoint2: NSPoint(x: 41 + dx, y: 20))
        curl.lineWidth = 4; curl.lineCapStyle = .round; curl.stroke()
        ink.setFill()
        for ex: CGFloat in [32, 46] {
            NSBezierPath(ovalIn: NSRect(x: ex + dx - 3.5, y: 52.5, width: 7, height: 7)).fill()
        }
        let smile = NSBezierPath()
        smile.move(to: NSPoint(x: 31 + dx, y: 68))
        smile.curve(to: NSPoint(x: 47 + dx, y: 68), controlPoint1: NSPoint(x: 36 + dx, y: 74), controlPoint2: NSPoint(x: 42 + dx, y: 74))
        smile.lineWidth = 3.5; smile.lineCapStyle = .round; smile.stroke()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try render(base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try render(base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
let out = root.appendingPathComponent("Resources/AppIcon.icns")
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", out.path]
try p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "Wrote \(out.path)" : "iconutil failed")
