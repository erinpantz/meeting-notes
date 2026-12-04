// Builds AppIcon.icns from Erin's Figma exports in AppIcon/source.
// The Figma artwork is a full square; macOS (Sequoia and earlier) expects the icon drawn
// inside a rounded square (824 of 1024, corner radius 185) with a transparent margin,
// so each size is placed into that shape here.
// Run: swift AppIcon/make-icns.swift   (from the project folder)
import AppKit

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("AppIcon")
let src = root.appendingPathComponent("source")
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func render(_ source: String, pixels: Int, to name: String) {
    let img = NSImage(contentsOf: src.appendingPathComponent(source))!
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    let s = CGFloat(pixels) / 1024
    let shape = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    NSBezierPath(roundedRect: shape, xRadius: 185 * s, yRadius: 185 * s).addClip()
    img.draw(in: shape)
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: iconset.appendingPathComponent(name))
}

// Erin drew the 16 and 32 point sizes separately so they stay crisp.
render("app-icon-16.png", pixels: 16, to: "icon_16x16.png")
render("app-icon-16@2x.png", pixels: 32, to: "icon_16x16@2x.png")
render("app-icon-32.png", pixels: 32, to: "icon_32x32.png")
render("app-icon-32@2x.png", pixels: 64, to: "icon_32x32@2x.png")
for pt in [128, 256, 512] {
    render("app-icon-1024.png", pixels: pt, to: "icon_\(pt)x\(pt).png")
    render("app-icon-1024.png", pixels: pt * 2, to: "icon_\(pt)x\(pt)@2x.png")
}
let out = root.deletingLastPathComponent().appendingPathComponent("AppIcon.icns")
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", out.path]
try! p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "Wrote \(out.path)" : "iconutil failed")
