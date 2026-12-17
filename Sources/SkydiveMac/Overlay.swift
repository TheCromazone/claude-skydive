import AppKit
import QuartzCore
import SkydiveCore

extension InkColor {
    public var nsColor: NSColor {
        switch self {
        case .coral: return NSColor(srgbRed: 1.00, green: 0.42, blue: 0.33, alpha: 1)
        case .sky: return NSColor(srgbRed: 0.26, green: 0.66, blue: 1.00, alpha: 1)
        case .mint: return NSColor(srgbRed: 0.18, green: 0.82, blue: 0.62, alpha: 1)
        case .sun: return NSColor(srgbRed: 1.00, green: 0.76, blue: 0.20, alpha: 1)
        case .violet: return NSColor(srgbRed: 0.62, green: 0.45, blue: 1.00, alpha: 1)
        }
    }
}

/// A non-activating panel may still own the keyboard after Return or Allow.
/// Yielding is a separate step. Recheck the live state before moving anything.
public enum PanelAction: Sendable {
    case stop, writing, question, busy, yieldKeyboard, proceed

    public static func decide(isKey: Bool, hasDraft: Bool, question: Bool, access: Bool, busy: Bool,
                              mouseDown: Bool, ownsPoint: Bool = true, hasRoom: Bool = true) -> Self {
        if question || access { return .question }
        if isKey && hasDraft { return .writing }
        if busy || mouseDown { return .busy }
        guard ownsPoint, hasRoom else { return .stop }
        return isKey ? .yieldKeyboard : .proceed
    }
}

/// See-through layer over each display for Claude's drawings and the glow around its pointer.
/// Clicks go straight through it.
@MainActor public final class Overlay {
    private final class Sheet: NSPanel {
        let ink = CALayer(), glow = CAShapeLayer()
        init(_ display: DisplayInfo) {
            super.init(contentRect: Overlay.cocoa(display.bounds), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            isOpaque = false
            backgroundColor = .clear
            hasShadow = false
            ignoresMouseEvents = true
            isReleasedWhenClosed = false
            hidesOnDeactivate = false
            level = .screenSaver
            animationBehavior = .none
            collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            let v = NSView(frame: CGRect(origin: .zero, size: display.bounds.size))
            contentView = v
            setAccessibilityElement(false)
            v.setAccessibilityElement(false)
            let top = InkRenderer.topLeftLayer(in: v)
            ink.frame = v.bounds
            top.addSublayer(ink)
            glow.bounds = CGRect(x: 0, y: 0, width: 52, height: 52)
            glow.path = CGPath(ellipseIn: glow.bounds.insetBy(dx: 6, dy: 6), transform: nil)
            glow.fillColor = InkColor.coral.nsColor.withAlphaComponent(0.16).cgColor
            glow.strokeColor = InkColor.coral.nsColor.withAlphaComponent(0.85).cgColor
            glow.lineWidth = 2.5
            glow.opacity = 0
            top.addSublayer(glow)
        }
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private var sheets: [CGDirectDisplayID: Sheet] = [:]
    private var fade: Task<Void, Never>?
    private var glowing = false
    /// How long drawings stay once nothing new is drawn.
    public static let lifetime = Duration.seconds(30)

    public init() {}

    /// Global top-left coordinates to AppKit's bottom-left ones.
    public static func cocoa(_ r: CGRect) -> CGRect {
        let h = CGDisplayBounds(CGMainDisplayID()).height
        return CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
    }

    /// Keep the whole panel, including Stop, on its display and clear of other floating windows.
    nonisolated public static func panelDestination(_ panel: CGRect, in visible: CGRect, avoiding others: [CGRect]) -> CGRect? {
        let step = panel.height + 8
        return [panel.offsetBy(dx: 0, dy: -step), panel.offsetBy(dx: 0, dy: step)].first { spot in
            visible.contains(spot) && !others.contains(where: spot.intersects)
        }
    }

    private func sheet(for d: DisplayInfo) -> Sheet {
        if let s = sheets[d.id], s.frame == Self.cocoa(d.bounds) { return s }
        sheets[d.id]?.orderOut(nil)
        let s = Sheet(d)
        sheets[d.id] = s
        return s
    }

    public func draw(_ drawing: Drawing, mapper: DisplayMapper) {
        let frame = CGRect(x: mapper.display.x, y: mapper.display.y, width: mapper.display.width, height: mapper.display.height)
        guard let d = DisplayInfo.all().first(where: { $0.bounds == frame }) ?? DisplayInfo.containing(CGPoint(x: frame.midX, y: frame.midY)) else { return }
        let s = sheet(for: d)
        if drawing.clearsFirst { clear(animated: false) }
        guard !drawing.shapes.isEmpty else { return }
        s.orderFrontRegardless()
        let scale = mapper.display.width / mapper.image.width
        var delay = 0.0
        for shape in drawing.shapes {
            for l in InkRenderer.layers(for: shape, color: drawing.color.nsColor, scale: scale, canvas: d.bounds.size, contentsScale: s.backingScaleFactor, delay: delay) {
                s.ink.addSublayer(l)
            }
            delay += 0.10
        }
        fade?.cancel()
        fade = Task { [weak self] in
            try? await Task.sleep(for: Self.lifetime)
            if !Task.isCancelled { self?.clear(animated: true) }
        }
    }

    public var hasInk: Bool { sheets.values.contains { !($0.ink.sublayers ?? []).isEmpty } }

    public func clear(animated: Bool) {
        fade?.cancel()
        for s in sheets.values {
            let old = s.ink.sublayers ?? []
            guard !old.isEmpty else { continue }
            if animated {
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.35)
                CATransaction.setCompletionBlock { old.forEach { $0.removeFromSuperlayer() } }
                old.forEach { $0.opacity = 0 }
                CATransaction.commit()
            } else { old.forEach { $0.removeFromSuperlayer() } }
        }
    }

    /// A soft ring follows the pointer while Claude is moving it, so it is always clear who is driving.
    public func pointer(at p: CGPoint) {
        guard glowing, let d = DisplayInfo.containing(p) else { return }
        let s = sheet(for: d)
        if !s.isVisible { s.orderFrontRegardless() }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        s.glow.position = CGPoint(x: p.x - d.bounds.minX, y: p.y - d.bounds.minY)
        s.glow.opacity = 1
        for other in sheets.values where other !== s { other.glow.opacity = 0 }
        CATransaction.commit()
    }

    public func setGlow(_ on: Bool) {
        glowing = on
        if !on { for s in sheets.values { s.glow.opacity = 0 } }
    }
}

/// Turns shapes into layers that draw themselves in with a hand-drawn stroke.
public enum InkRenderer {
    /// A layer whose origin is the top-left corner. AppKit resets the flip on a view's own layer, so this one
    /// sits inside it.
    @MainActor public static func topLeftLayer(in v: NSView) -> CALayer {
        v.wantsLayer = true
        let l = CALayer()
        l.frame = v.bounds
        l.isGeometryFlipped = true
        v.layer!.addSublayer(l)
        return l
    }

    public static func layers(for shape: Shape, color: NSColor, scale k: Double, canvas: CGSize, contentsScale: CGFloat, delay: Double) -> [CALayer] {
        func p(_ q: Point) -> CGPoint { CGPoint(x: q.x * k, y: q.y * k) }
        func r(_ q: Rect) -> CGRect { CGRect(x: q.x * k, y: q.y * k, width: q.width * k, height: q.height * k) }
        func stroke(_ path: CGPath, width: CGFloat = 4.5, seconds: Double = 0.38) -> CAShapeLayer {
            let l = CAShapeLayer()
            l.path = path
            l.strokeColor = color.cgColor
            l.fillColor = nil
            l.lineWidth = width
            l.lineCap = .round
            l.lineJoin = .round
            l.shadowColor = NSColor.black.cgColor
            l.shadowOpacity = 0.35
            l.shadowRadius = 3
            l.shadowOffset = CGSize(width: 0, height: 1)
            let a = CABasicAnimation(keyPath: "strokeEnd")
            a.fromValue = 0
            a.toValue = 1
            a.duration = seconds
            a.beginTime = CACurrentMediaTime() + delay
            a.fillMode = .backwards
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            l.add(a, forKey: "draw")
            return l
        }
        switch shape {
        case .circle(let c, let radius):
            // Slightly more than a full turn, starting off-centre, like a pen circling something.
            let path = CGMutablePath(), centre = p(c), rad = max(radius * k, 14)
            for i in 0...64 {
                let t = Double(i) / 64, a = -2.2 + t * 2 * .pi * 1.06
                let wobble = rad * (1 + 0.035 * sin(a * 2) + 0.03 * t)
                let q = CGPoint(x: centre.x + cos(a) * wobble, y: centre.y + sin(a) * wobble)
                i == 0 ? path.move(to: q) : path.addLine(to: q)
            }
            return [stroke(path, seconds: 0.45)]
        case .box(let b):
            return [stroke(CGPath(roundedRect: r(b).insetBy(dx: -4, dy: -4), cornerWidth: 8, cornerHeight: 8, transform: nil), seconds: 0.45)]
        case .highlight(let b):
            let l = CAShapeLayer()
            l.path = CGPath(roundedRect: r(b).insetBy(dx: -3, dy: -3), cornerWidth: 6, cornerHeight: 6, transform: nil)
            l.fillColor = color.withAlphaComponent(0.38).cgColor
            return [l]
        case .arrow(let a, let b):
            let from = p(a), to = p(b)
            let dx = to.x - from.x, dy = to.y - from.y, len = max(hypot(dx, dy), 1)
            let mid = CGPoint(x: (from.x + to.x) / 2 - dy / len * min(len * 0.14, 40), y: (from.y + to.y) / 2 + dx / len * min(len * 0.14, 40))
            let shaft = CGMutablePath()
            shaft.move(to: from)
            shaft.addQuadCurve(to: to, control: mid)
            let angle = atan2(to.y - mid.y, to.x - mid.x), size = min(max(len * 0.18, 13), 24)
            let head = CGMutablePath()
            head.move(to: CGPoint(x: to.x - cos(angle - 0.5) * size, y: to.y - sin(angle - 0.5) * size))
            head.addLine(to: to)
            head.addLine(to: CGPoint(x: to.x - cos(angle + 0.5) * size, y: to.y - sin(angle + 0.5) * size))
            return [stroke(shaft), stroke(head, seconds: 0.18)]
        case .line(let pts):
            let path = CGMutablePath()
            path.addLines(between: pts.map(p))
            return [stroke(path)]
        case .label(let text, let at):
            let font = NSFont.systemFont(ofSize: 15, weight: .semibold)
            let s = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
            let box = s.boundingRect(with: CGSize(width: 300, height: 400), options: [.usesLineFragmentOrigin, .usesFontLeading])
            let size = CGSize(width: ceil(box.width) + 24, height: ceil(box.height) + 14)
            var o = p(at)
            o.x = min(max(o.x, 8), max(8, canvas.width - size.width - 8))
            o.y = min(max(o.y, 8), max(8, canvas.height - size.height - 8))
            let bg = CALayer()
            bg.frame = CGRect(origin: o, size: size)
            bg.backgroundColor = NSColor(srgbRed: 0.10, green: 0.09, blue: 0.16, alpha: 0.94).cgColor
            bg.cornerRadius = 10
            bg.borderColor = color.cgColor
            bg.borderWidth = 1.5
            bg.shadowOpacity = 0.35
            bg.shadowRadius = 6
            bg.shadowOffset = CGSize(width: 0, height: 2)
            let t = CATextLayer()
            t.frame = CGRect(x: 12, y: 7, width: size.width - 22, height: size.height - 12)
            t.string = s
            t.isWrapped = true
            t.contentsScale = contentsScale
            bg.addSublayer(t)
            return [bg]
        }
    }
}
