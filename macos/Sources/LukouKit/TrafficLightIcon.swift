import AppKit

public enum TrafficLightIcon {
  public enum Variant: Sendable { case dock, menuBar, browser }

  private struct Lamp {
    let y: CGFloat
    let core: NSColor
    let edge: NSColor
    let glow: NSColor
  }

  private static let lamps: [Lamp] = [
    Lamp(y: 694, core: srgb(1.00, 0.45, 0.40), edge: srgb(0.84, 0.17, 0.16), glow: srgb(1.00, 0.27, 0.23, 0.34)),
    Lamp(y: 512, core: srgb(1.00, 0.85, 0.25), edge: srgb(0.88, 0.59, 0.04), glow: srgb(1.00, 0.78, 0.12, 0.30)),
    Lamp(y: 330, core: srgb(0.35, 0.90, 0.50), edge: srgb(0.11, 0.65, 0.28), glow: srgb(0.19, 0.82, 0.35, 0.32)),
  ]

  @MainActor public static func image(side: Int, variant: Variant, scale: Int = 2) -> NSImage {
    let img = NSImage(size: NSSize(width: side, height: side))
    if let rep = bitmap(side: side, variant: variant, scale: scale) {
      rep.size = img.size
      img.addRepresentation(rep)
    }
    img.isTemplate = false
    return img
  }

  @MainActor public static func png(side: Int, variant: Variant, scale: Int = 1) -> Data? {
    bitmap(side: side, variant: variant, scale: scale)?.representation(using: .png, properties: [:])
  }

  @MainActor private static func bitmap(side: Int, variant: Variant, scale: Int) -> NSBitmapImageRep? {
    guard side > 0, side <= 1_024, (1...3).contains(scale),
      let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: side * scale, pixelsHigh: side * scale, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB,
        bytesPerRow: 0, bitsPerPixel: 0),
      let srgbRep = rep.retagging(with: .sRGB),
      let ctx = NSGraphicsContext(bitmapImageRep: srgbRep)
    else { return nil }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    defer { NSGraphicsContext.restoreGraphicsState() }

    let px = CGFloat(side * scale)
    ctx.cgContext.clear(CGRect(x: 0, y: 0, width: px, height: px))
    ctx.imageInterpolation = .high
    let scaleFactor = px / (variant == .dock ? 1_024 : 18)
    ctx.cgContext.scaleBy(x: scaleFactor, y: scaleFactor)

    switch variant {
    case .dock: drawDock()
    case .browser: drawCompact(background: srgb(0.09, 0.10, 0.12), inset: 1.0, radius: 4.2)
    case .menuBar: drawCompact(background: srgb(0.12, 0.13, 0.15), inset: 2.2, radius: 3.4)
    }
    return srgbRep
  }

  private static func drawDock() {
    let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = NSBezierPath(roundedRect: tile, xRadius: 186, yRadius: 186)
    NSGradient(colors: [srgb(0.17, 0.18, 0.21), srgb(0.08, 0.09, 0.11)])?.draw(in: tilePath, angle: -90)
    srgb(1, 1, 1, 0.12).setStroke()
    tilePath.lineWidth = 4
    tilePath.stroke()

    let housing = NSRect(x: 342, y: 184, width: 340, height: 656)
    let housePath = NSBezierPath(roundedRect: housing, xRadius: 120, yRadius: 120)
    srgb(0.05, 0.06, 0.08).setFill()
    housePath.fill()
    srgb(1, 1, 1, 0.08).setStroke()
    housePath.lineWidth = 5
    housePath.stroke()

    for lamp in lamps {
      let glowRect = NSRect(x: 512 - 110, y: lamp.y - 110, width: 220, height: 220)
      NSGradient(starting: lamp.glow, ending: lamp.glow.withAlphaComponent(0))?
        .draw(in: NSBezierPath(ovalIn: glowRect), relativeCenterPosition: .zero)
      let bulbRect = NSRect(x: 512 - 68, y: lamp.y - 68, width: 136, height: 136)
      NSGradient(starting: lamp.core, ending: lamp.edge)?
        .draw(in: NSBezierPath(ovalIn: bulbRect), relativeCenterPosition: NSPoint(x: -0.22, y: 0.25))
    }
  }

  private static func drawCompact(background: NSColor, inset: CGFloat, radius: CGFloat) {
    let housing = NSRect(x: inset + 2.4, y: inset, width: 18 - (inset + 2.4) * 2, height: 18 - inset * 2)
    let path = NSBezierPath(roundedRect: housing, xRadius: radius, yRadius: radius)
    background.setFill()
    path.fill()
    srgb(1, 1, 1, 0.18).setStroke()
    path.lineWidth = 0.8
    path.stroke()

    let ys: [CGFloat] = [13.2, 9.0, 4.8]
    for (idx, lamp) in lamps.enumerated() {
      let r: CGFloat = 1.65
      lamp.core.setFill()
      NSBezierPath(ovalIn: NSRect(x: 9.0 - r, y: ys[idx] - r, width: r * 2, height: r * 2)).fill()
    }
  }

  private static func srgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r, green: g, blue: b, alpha: a)
  }
}
