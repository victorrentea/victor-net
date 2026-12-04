#!/usr/bin/env swift
// The app icon: four signal bars, the GSM sign, drawn here (own artwork, no emoji, no SF Symbol).
//
//   swift tools/make-icon.swift [out.png]     (default: assets/AppIcon.png)
import AppKit

// Shared preamble (same in every Victor app): a graphite rounded square on Apple's
// grid, the colourful symbol drawn large on it. A tile is not optional: macOS 26
// shrinks a borderless icon into a grey tile of its own (tried 2026-12-04).
let side: CGFloat = 1024
func render(_ out: String, _ draw: () -> Void) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(side), pixelsHigh: Int(side),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // Apple's icon grid: an 824-pt rounded square centred in 1024, corner ~185.
    let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
    let shape = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
    fill(shape, [rgb(70, 73, 84), rgb(26, 27, 33)])
    NSGraphicsContext.saveGraphicsState()
    shape.addClip()
    // The symbol is drawn on the full 1024 canvas, then shrunk into the tile.
    let t = NSAffineTransform()
    t.translateX(by: 512, yBy: 512); t.scale(by: 0.74); t.translateX(by: -512, yBy: -512)
    t.concat()
    draw()
    NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
    print("wrote \(out)")
}
func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
}
/// Fills `path` with a gradient, under one soft shadow cast by the whole shape.
func fill(_ path: NSBezierPath, _ colors: [NSColor], angle: CGFloat = -90, shadow: Bool = true) {
    if shadow {
        NSGraphicsContext.saveGraphicsState()
        let s = NSShadow()
        s.shadowColor = NSColor.black.withAlphaComponent(0.35)
        s.shadowBlurRadius = 22
        s.shadowOffset = NSSize(width: 0, height: -10)
        s.set()
        colors[0].setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
    }
    NSGradient(colors: colors)!.draw(in: path, angle: angle)
}
func stroke(_ path: NSBezierPath, _ color: NSColor, _ width: CGFloat) {
    color.setStroke(); path.lineWidth = width; path.stroke()
}
render(CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "assets/AppIcon.png") {
    // Four ascending signal bars, the GSM sign.
    let heights: [CGFloat] = [230, 390, 550, 720]
    let bars = NSBezierPath()
    for (i, h) in heights.enumerated() {
        let x = 132 + CGFloat(i) * 200
        bars.append(NSBezierPath(roundedRect: NSRect(x: x, y: 150, width: 160, height: h), xRadius: 40, yRadius: 40))
    }
    fill(bars, [rgb(90, 235, 160), rgb(20, 150, 120)], angle: -90)
    NSGraphicsContext.saveGraphicsState()
    bars.addClip()
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.35), NSColor.white.withAlphaComponent(0)])!
        .draw(in: NSRect(x: 0, y: 150, width: 1024, height: 720), angle: 30)
    NSGraphicsContext.restoreGraphicsState()
}
