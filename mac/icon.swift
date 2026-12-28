// Draws AppIcon.icns: a Mac window that continues onto a tablet. Usage: swift icon.swift OUTPUT_DIR
import AppKit
let out = CommandLine.arguments[1], set = out + "/AppIcon.iconset"
try! FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
func color(_ h: Int) -> NSColor { NSColor(srgbRed: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1) }
func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> NSBezierPath { NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: r, yRadius: r) }
var unit: CGFloat = 1  // shadows ignore the drawing scale, so it is applied by hand
func shadow(_ blur: CGFloat, _ dy: CGFloat, _ a: CGFloat) { let s = NSShadow(); s.shadowBlurRadius = blur * unit; s.shadowOffset = NSSize(width: 0, height: dy * unit); s.shadowColor = NSColor.black.withAlphaComponent(a); s.set() }
func draw() {  // on a 1024 x 1024 canvas
  let ctx = NSGraphicsContext.current!
  let base = box(100, 100, 824, 824, 186)
  ctx.saveGraphicsState(); shadow(24, -10, 0.3); color(0x2A4BD8).setFill(); base.fill(); ctx.restoreGraphicsState()
  NSGradient(starting: color(0x5B8CFF), ending: color(0x2B3FC4))!.draw(in: base, angle: -90)
  // Mac display with its stand
  color(0xC9D4F5).setFill(); box(352, 268, 120, 110, 8).fill(); box(292, 250, 240, 34, 17).fill()
  ctx.saveGraphicsState(); shadow(26, -10, 0.28); color(0xF5F7FF).setFill(); box(186, 356, 480, 356, 34).fill(); ctx.restoreGraphicsState()
  let screen = box(212, 382, 428, 304, 14); NSGradient(starting: color(0x26326E), ending: color(0x141B45))!.draw(in: screen, angle: -90)
  // tablet in front
  ctx.saveGraphicsState(); shadow(34, -12, 0.45); color(0x10131F).setFill(); box(560, 232, 264, 408, 38).fill(); ctx.restoreGraphicsState()
  let glass = box(582, 276, 220, 320, 10); NSGradient(starting: color(0x26326E), ending: color(0x141B45))!.draw(in: glass, angle: -90)
  color(0x3A415C).setFill(); box(683, 610, 18, 18, 9).fill()
  // one window running across both screens
  for clip in [screen, glass] {
    ctx.saveGraphicsState(); clip.addClip()
    if clip === screen { let p = NSBezierPath(rect: NSRect(x: 0, y: 0, width: 1024, height: 1024)); p.append(box(560, 232, 264, 408, 38)); p.windingRule = .evenOdd; p.addClip() }
    NSGradient(starting: color(0xFFD15C), ending: color(0xFF8A3D))!.draw(in: box(420, 420, 330, 130, 22), angle: -90)
    ctx.restoreGraphicsState()
  }
}
for (pt, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
  let px = pt * scale
  let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
  unit = CGFloat(px) / 1024
  let t = NSAffineTransform(); t.scale(by: unit); t.concat(); draw()
  try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(set)/icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"))
}
