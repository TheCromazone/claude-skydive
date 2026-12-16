import AppKit

/// The app's mark: a pointer in free fall towards a landing target. Original artwork, drawn in code so the
/// icon, menu bar glyph and in-app orb always match.
public enum Logo {
    private static func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: a)
    }

    /// An arrow pointer with its tip at the origin, pointing straight down, one unit long.
    static func pointer() -> CGPath {
        let p = CGMutablePath()
        p.move(to: .zero)
        for q in [(0.37, 0.80), (0.115, 0.69), (0.115, 1.0), (-0.115, 1.0), (-0.115, 0.69), (-0.37, 0.80)] { p.addLine(to: CGPoint(x: q.0, y: q.1)) }
        p.closeSubpath()
        return p
    }

    /// A streak that swells in the middle and fades to points at both ends.
    static func streak(_ length: CGFloat, _ width: CGFloat) -> CGPath {
        let p = CGMutablePath()
        p.move(to: .zero)
        p.addQuadCurve(to: CGPoint(x: 0, y: length), control: CGPoint(x: width, y: length * 0.25))
        p.addQuadCurve(to: .zero, control: CGPoint(x: -width, y: length * 0.25))
        return p
    }

    /// Draws into a square of side `s`, y up. `margin` leaves the standard gap around a Mac app icon.
    public static func drawIcon(in c: CGContext, size s: CGFloat, margin: Bool = true) {
        c.saveGState()
        let inset = margin ? s * 100 / 1024 : 0
        let box = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
        let w = box.width
        let shape = NSBezierPath(roundedRect: box, xRadius: w * 0.2257, yRadius: w * 0.2257).cgPath
        if margin {
            c.saveGState()
            c.setShadow(offset: CGSize(width: 0, height: -s * 0.010), blur: s * 0.022, color: rgb(0x000000, 0.35))
            c.addPath(shape); c.setFillColor(rgb(0x2A1670)); c.fillPath()
            c.restoreGState()
        }
        c.addPath(shape); c.clip()
        c.translateBy(x: box.minX, y: box.minY)
        c.scaleBy(x: w, y: w)  // unit square from here on

        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        // Dawn from altitude: night above, sunrise below.
        let sky = CGGradient(colorsSpace: space, colors: [rgb(0x15104A), rgb(0x3D1F96), rgb(0xA63A9B), rgb(0xFF6A4D), rgb(0xFFB566)] as CFArray,
                             locations: [0, 0.34, 0.62, 0.84, 1])!
        c.drawLinearGradient(sky, start: CGPoint(x: 0.36, y: 1), end: CGPoint(x: 0.60, y: 0), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        let sun = CGGradient(colorsSpace: space, colors: [rgb(0xFFE3A8, 0.95), rgb(0xFFC070, 0)] as CFArray, locations: [0, 1])!
        c.drawRadialGradient(sun, startCenter: CGPoint(x: 0.40, y: 0.20), startRadius: 0, endCenter: CGPoint(x: 0.40, y: 0.20), endRadius: 0.50, options: [])

        // Landing target, seen at an angle.
        c.saveGState()
        c.translateBy(x: 0.40, y: 0.205)
        c.scaleBy(x: 1, y: 0.40)
        for (r, width, a) in [(0.335, 0.030, 0.42), (0.225, 0.036, 0.70), (0.115, 0.042, 0.98)] as [(CGFloat, CGFloat, CGFloat)] {
            c.setStrokeColor(rgb(0xFFFFFF, a))
            c.setLineWidth(width)
            c.strokeEllipse(in: CGRect(x: -r, y: -r, width: r * 2, height: r * 2))
        }
        c.restoreGState()

        // Everything falling shares one direction, down and to the left, onto the target.
        c.translateBy(x: 0.405, y: 0.222)
        c.rotate(by: -0.42)
        for (x, y, len, width, a) in [(-0.150, 0.565, 0.27, 0.030, 0.70), (0.150, 0.565, 0.34, 0.030, 0.70), (0.0, 0.665, 0.30, 0.040, 0.92),
                                      (0.285, 0.400, 0.26, 0.022, 0.45), (-0.285, 0.400, 0.22, 0.022, 0.45)] as [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] {
            c.saveGState()
            c.translateBy(x: x, y: y)
            c.addPath(streak(len, width)); c.setFillColor(rgb(0xFFFFFF, a)); c.fillPath()
            c.restoreGState()
        }
        c.scaleBy(x: 0.565, y: 0.565)
        c.setShadow(offset: CGSize(width: s * 0.004, height: -s * 0.016), blur: s * 0.035, color: rgb(0x1A0B45, 0.55))
        c.beginTransparencyLayer(auxiliaryInfo: nil)
        c.setLineJoin(.round)
        c.setLineWidth(0.075)
        c.addPath(pointer()); c.setStrokeColor(rgb(0xFFFFFF)); c.strokePath()
        c.addPath(pointer()); c.setFillColor(rgb(0xFFFFFF)); c.fillPath()
        c.endTransparencyLayer()
        c.setShadow(offset: .zero, blur: 0, color: nil)
        // The shaded half gives the pointer a fold, like a paper dart.
        let fold = CGMutablePath()
        fold.addLines(between: [.zero, CGPoint(x: 0.37, y: 0.80), CGPoint(x: 0.115, y: 0.69), CGPoint(x: 0.115, y: 1.0), CGPoint(x: 0, y: 1.0)])
        fold.closeSubpath()
        c.addPath(fold); c.setFillColor(rgb(0xD9CFFF)); c.fillPath()
        c.restoreGState()
    }

    /// One-colour version for the menu bar.
    static func drawGlyph(in c: CGContext, size s: CGFloat) {
        c.saveGState()
        c.scaleBy(x: s, y: s)
        c.setStrokeColor(.black); c.setFillColor(.black)
        c.setLineCap(.round)
        c.setLineWidth(0.08)
        // Landing rings, open where the pointer comes in.
        c.addEllipse(in: CGRect(x: 0.06, y: 0.05, width: 0.62, height: 0.30))
        c.strokePath()
        c.translateBy(x: 0.37, y: 0.20)
        c.rotate(by: -0.55)
        // A clear edge keeps the pointer readable over the ring.
        c.setBlendMode(.clear)
        c.setLineJoin(.round)
        c.saveGState(); c.scaleBy(x: 0.62, y: 0.62); c.setLineWidth(0.30); c.addPath(pointer()); c.drawPath(using: .fillStroke); c.restoreGState()
        c.setBlendMode(.normal)
        c.saveGState(); c.scaleBy(x: 0.62, y: 0.62); c.setLineWidth(0.06); c.addPath(pointer()); c.drawPath(using: .fillStroke); c.restoreGState()
        c.setLineWidth(0.07)
        for (x, y, l) in [(-0.17, 0.66, 0.13), (0.17, 0.66, 0.16), (0, 0.76, 0.14)] as [(CGFloat, CGFloat, CGFloat)] {
            c.move(to: CGPoint(x: x, y: y)); c.addLine(to: CGPoint(x: x, y: y + l)); c.strokePath()
        }
        c.restoreGState()
    }

    public static func iconImage(_ points: CGFloat, margin: Bool = false) -> NSImage {
        NSImage(size: CGSize(width: points, height: points), flipped: false) { r in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            drawIcon(in: c, size: r.width, margin: margin)
            return true
        }
    }

    public static func menuBarImage() -> NSImage {
        let i = NSImage(size: CGSize(width: 18, height: 18), flipped: false) { r in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            drawGlyph(in: c, size: r.width)
            return true
        }
        i.isTemplate = true
        i.accessibilityDescription = "Claude Skydive"
        return i
    }

    public static func png(_ pixels: Int, glyph: Bool = false) -> Data? {
        guard let c = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        if glyph { drawGlyph(in: c, size: CGFloat(pixels)) } else { drawIcon(in: c, size: CGFloat(pixels)) }
        return c.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
    }
}
