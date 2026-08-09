// Draws the application icon and writes icon_1024.png next to itself.
// Run with: swift tools/make-icon.swift
//
// The squircle is drawn here rather than left to the system: macOS does not mask
// application icons, so the shape has to be part of the artwork. Proportions follow
// Apple's grid — an 824pt shape on a 1024pt canvas, leaving room for the shadow.

import AppKit

let side: CGFloat = 1024
let inset: CGFloat = 100                       // (1024 - 824) / 2
let plate = NSRect(x: inset, y: inset, width: side - inset * 2, height: side - inset * 2)

// Draw into a bitmap of an exact pixel size. NSImage.lockFocus would follow the
// screen's backing scale and quietly produce 2048 on a Retina Mac.
guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                 pixelsWide: Int(side), pixelsHigh: Int(side),
                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                 isPlanar: false, colorSpaceName: .deviceRGB,
                                 bytesPerRow: 0, bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: rep) else { exit(1) }
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context
let ctx = context.cgContext

// MARK: Plate

let squircle = NSBezierPath(roundedRect: plate, xRadius: 185, yRadius: 185)

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 36,
              color: NSColor(white: 0, alpha: 0.35).cgColor)
NSColor.black.setFill()
squircle.fill()
ctx.restoreGState()

ctx.saveGState()
squircle.addClip()
NSGradient(colors: [NSColor(srgbRed: 0.22, green: 0.24, blue: 0.29, alpha: 1),
                    NSColor(srgbRed: 0.07, green: 0.08, blue: 0.10, alpha: 1)])?
    .draw(in: plate, angle: -90)
// A soft highlight along the top edge, the way macOS plates catch light.
NSGradient(colors: [NSColor(white: 1, alpha: 0.14), NSColor(white: 1, alpha: 0)])?
    .draw(in: NSRect(x: plate.minX, y: plate.midY, width: plate.width, height: plate.height / 2),
          angle: -90)
ctx.restoreGState()

// MARK: Screen outline, 16:9

// Slightly narrower than centre-fit: the incoming-signal mark on the left needs room.
let screenWidth: CGFloat = 470
let screenHeight = (screenWidth * 9 / 16).rounded()
let screen = NSRect(x: (side - screenWidth) / 2 + 30, y: (side - screenHeight) / 2 + 6,
                    width: screenWidth, height: screenHeight)
let screenPath = NSBezierPath(roundedRect: screen, xRadius: 34, yRadius: 34)
screenPath.lineWidth = 30

ctx.saveGState()
ctx.setShadow(offset: .zero, blur: 26,
              color: NSColor(srgbRed: 0.35, green: 0.78, blue: 1, alpha: 0.55).cgColor)
NSColor(srgbRed: 0.93, green: 0.96, blue: 1, alpha: 1).setStroke()
screenPath.stroke()
ctx.restoreGState()

// MARK: Play triangle

let triangle = NSBezierPath()
let cx = screen.midX + 12, cy = screen.midY, r: CGFloat = 62
triangle.move(to: NSPoint(x: cx - r * 0.55, y: cy + r * 0.62))
triangle.line(to: NSPoint(x: cx + r * 0.72, y: cy))
triangle.line(to: NSPoint(x: cx - r * 0.55, y: cy - r * 0.62))
triangle.close()
triangle.lineJoinStyle = .round
triangle.lineWidth = 22
NSColor(srgbRed: 0.35, green: 0.78, blue: 1, alpha: 1).setStroke()
NSColor(srgbRed: 0.35, green: 0.78, blue: 1, alpha: 1).setFill()
triangle.stroke()
triangle.fill()

// MARK: Signal arriving from the left — the "capture" half of the idea

let origin = NSPoint(x: plate.minX + 96, y: screen.midY)

let cable = NSBezierPath()
cable.move(to: origin)
cable.line(to: NSPoint(x: screen.minX - 40, y: screen.midY))
cable.lineWidth = 26
cable.lineCapStyle = .round
NSColor(white: 1, alpha: 0.55).setStroke()
cable.stroke()

// Two arcs, not three: at 32pt anything finer collapses into a smudge.
for (index, radius) in [CGFloat(52), 92].enumerated() {
    let arc = NSBezierPath()
    arc.appendArc(withCenter: origin, radius: radius, startAngle: -48, endAngle: 48)
    arc.lineWidth = 24
    arc.lineCapStyle = .round
    NSColor(white: 1, alpha: index == 0 ? 0.5 : 0.28).setStroke()
    arc.stroke()
}

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else {
    print("could not render")
    exit(1)
}
let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png")
try png.write(to: out)
print("written: \(out.path)")
