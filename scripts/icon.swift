// Draws the app icon: three lanes of a commit graph. Usage: icon.swift <output.iconset>
import AppKit

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

func color(_ v: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
}

func draw(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let t = NSAffineTransform()
    t.scale(by: CGFloat(pixels) / 1024)
    t.concat()
    color(0x1B1F27).setFill()
    NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 186, yRadius: 186).fill()
    func line(_ c: UInt32, _ build: (NSBezierPath) -> Void) {
        let p = NSBezierPath(); p.lineWidth = 52; p.lineCapStyle = .round; build(p); color(c).setStroke(); p.stroke()
    }
    func node(_ c: UInt32, _ x: CGFloat, _ y: CGFloat, _ r: CGFloat = 74) {
        color(0x1B1F27).setFill(); NSBezierPath(ovalIn: NSRect(x: x - r - 22, y: y - r - 22, width: 2 * r + 44, height: 2 * r + 44)).fill()
        color(c).setFill(); NSBezierPath(ovalIn: NSRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)).fill()
    }
    line(0xA98BF5) { $0.move(to: NSPoint(x: 380, y: 300)); $0.curve(to: NSPoint(x: 660, y: 520), controlPoint1: NSPoint(x: 580, y: 300), controlPoint2: NSPoint(x: 660, y: 370)); $0.line(to: NSPoint(x: 660, y: 690)) }
    line(0x2EC4B6) { $0.move(to: NSPoint(x: 380, y: 270)); $0.line(to: NSPoint(x: 380, y: 750)) }
    node(0x2EC4B6, 380, 300); node(0x2EC4B6, 380, 720); node(0xA98BF5, 660, 640)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}
for size in [16, 32, 128, 256, 512] {
    try draw(size).write(to: folder.appendingPathComponent("icon_\(size)x\(size).png"))
    try draw(size * 2).write(to: folder.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
