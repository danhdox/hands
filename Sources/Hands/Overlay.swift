import AppKit
import QuartzCore

/// A mark resolved to global screen points (top-left origin).
struct ResolvedMark {
    enum Kind { case ring, box, circle, underline, arrow, note }
    var kind: Kind
    var rect: CGRect        // zero-size rect for a point; arrow start in origin
    var end: CGPoint? = nil // arrow end
    var label: String?

    var anchor: CGPoint {
        switch kind {
        case .ring: return rect.origin
        case .arrow: return end ?? rect.origin
        default: return CGPoint(x: rect.midX, y: rect.midY)
        }
    }
}

/// The pen stroke a mark is drawn with, in global points (top-left origin), so an agent's pointer
/// can trace it while it appears.
struct PenTrace {
    var points: [CGPoint]
    var duration: Double
    /// Reveals the ink up to this fraction of the stroke (0...1). The pointer calls it every frame
    /// with its own progress, so the line is laid down exactly under the pen tip.
    var progress: ((Double) -> Void)?
}

/// One easing for every pen stroke and the pointer that traces it: quick off the mark, long soft landing.
enum PenEase {
    static let c1 = CGPoint(x: 0.42, y: 0), c2 = CGPoint(x: 0.18, y: 1)
    static var timing: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: Float(c1.x), Float(c1.y), Float(c2.x), Float(c2.y))
    }
    /// The same cubic Bézier as `timing`, solved for x = u.
    static func value(_ u: Double) -> Double {
        let u = max(0, min(1, u))
        func bez(_ t: Double, _ a: Double, _ b: Double) -> Double {
            let k = 1 - t
            return 3 * k * k * t * a + 3 * k * t * t * b + t * t * t
        }
        var t = u
        for _ in 0..<8 {
            let x = bez(t, c1.x, c2.x) - u
            let k = 1 - t
            let dx = 3 * k * k * c1.x + 6 * k * t * (c2.x - c1.x) + 3 * t * t * (1 - c2.x)
            if abs(dx) < 1e-6 { break }
            t = max(0, min(1, t - x / dx))
        }
        return bez(t, c1.y, c2.y)
    }
}

/// Fits a hand-drawn mark to the shape of what it marks: a snug loop round an icon, a flat oval
/// round a word or a line of text, a soft rounded rectangle round a button or card, and a loose
/// lasso round a big region. Points are in the same space as the rect passed in.
enum PenShape {
    enum Fit { case loop, oval, pill, lasso }

    static func fit(for r: CGRect) -> Fit {
        let w = r.width, h = r.height
        if h < 46, w / max(h, 1) >= 1.8 { return .oval }      // a word, a number, a line of text
        if max(w, h) < 60 { return .loop }                    // an icon or a small control
        if w > 420 || h > 260 { return .lasso }
        return .pill
    }

    /// A small, repeatable wobble per mark, so two marks never look stamped from one template.
    private static func seed(_ r: CGRect) -> Double {
        let s = sin(Double(r.minX) * 12.9898 + Double(r.minY) * 78.233 + Double(r.width) * 3.7) * 43758.5453
        return s - floor(s)
    }

    static func loop(around r: CGRect) -> [CGPoint] {
        let c = CGPoint(x: r.midX, y: r.midY)
        let fit = fit(for: r)
        var rx: Double, ry: Double, n: Double      // radii and superellipse exponent (2 = ellipse, higher = squarer)
        switch fit {
        case .loop:
            let rad = Double(max(r.width, r.height)) / 2 + 10
            rx = rad * 1.04; ry = rad; n = 2
        case .oval:
            rx = Double(r.width) / 2 + max(14, Double(r.height) * 0.55)
            ry = Double(r.height) / 2 + max(8, Double(r.height) * 0.32)
            n = 2.3
        case .pill:
            rx = Double(r.width) / 2 + 14; ry = Double(r.height) / 2 + 12; n = 3.2
        case .lasso:
            rx = Double(r.width) / 2 + 20; ry = Double(r.height) / 2 + 18; n = 4.5
        }
        let s = seed(r)
        let tilt = (s - 0.5) * (fit == .oval ? 0.06 : 0.03)            // a hand never draws level
        let start = -2.35 + (s - 0.5) * 0.5                             // starts upper-left, like a pen
        let sweep = 2 * Double.pi + 0.42                                // overshoots its start a little
        let steps = 120
        var pts: [CGPoint] = []
        pts.reserveCapacity(steps + 1)
        for i in 0...steps {
            let f = Double(i) / Double(steps)
            let t = start + sweep * f
            // Spirals in slightly, so the overlap sits beside the start, not on it.
            let grow = 1.035 - 0.06 * f
            let wob = 1 + 0.018 * sin(t * 2 + s * 6) + 0.01 * sin(t * 5 + s * 11)
            let cx = cos(t), sy = sin(t)
            let ex = (cx < 0 ? -1 : 1) * pow(abs(cx), 2 / n)
            let ey = (sy < 0 ? -1 : 1) * pow(abs(sy), 2 / n)
            let x = rx * grow * wob * ex, y = ry * grow * wob * ey
            pts.append(CGPoint(x: Double(c.x) + x * cos(tilt) - y * sin(tilt),
                               y: Double(c.y) + x * sin(tilt) + y * cos(tilt)))
        }
        return pts
    }

    /// A rounded rectangle hugging the thing, started at its top-left corner.
    static func box(around r: CGRect) -> [CGPoint] {
        let b = r.insetBy(dx: -7, dy: -6)
        let rad = min(12, b.height / 3, b.width / 3)
        let path = CGPath(roundedRect: b, cornerWidth: rad, cornerHeight: rad, transform: nil)
        return sample(path, spacing: 4)
    }

    static func underline(_ r: CGRect) -> [CGPoint] {
        let y = r.maxY + 5
        let a = CGPoint(x: r.minX - 3, y: y + 1.5), b = CGPoint(x: r.maxX + 4, y: y - 1.5)
        let ctrl = CGPoint(x: r.midX, y: y + 3.5)
        return (0...40).map { curve(a, ctrl, b, at: CGFloat($0) / 40) }
    }

    /// A point on a quadratic curve. In small steps, so older Swift compilers can type-check it.
    private static func curve(_ a: CGPoint, _ c: CGPoint, _ b: CGPoint, at t: CGFloat) -> CGPoint {
        let k: CGFloat = 1 - t
        let wa: CGFloat = k * k, wc: CGFloat = 2 * k * t, wb: CGFloat = t * t
        let x: CGFloat = wa * a.x + wc * c.x + wb * b.x
        let y: CGFloat = wa * a.y + wc * c.y + wb * b.y
        return CGPoint(x: x, y: y)
    }

    static func arrow(from a: CGPoint, to b: CGPoint) -> (shaft: [CGPoint], head: [CGPoint]) {
        let dx = b.x - a.x, dy = b.y - a.y
        let len = max(hypot(dx, dy), 1)
        // Stop just short of the target so the head points at it rather than covering it.
        let gap: CGFloat = 8
        let end = CGPoint(x: b.x - dx / len * gap, y: b.y - dy / len * gap)
        let ctrl = CGPoint(x: (a.x + end.x) / 2 - dy * 0.14, y: (a.y + end.y) / 2 + dx * 0.14)
        let shaft = (0...48).map { curve(a, ctrl, end, at: CGFloat($0) / 48) }
        let ang = atan2(end.y - ctrl.y, end.x - ctrl.x)
        let h: CGFloat = 15
        let head = [CGPoint(x: end.x - h * cos(ang - 0.5), y: end.y - h * sin(ang - 0.5)), end,
                    CGPoint(x: end.x - h * cos(ang + 0.5), y: end.y - h * sin(ang + 0.5))]
        return (shaft, head)
    }

    static func sample(_ path: CGPath, spacing: CGFloat) -> [CGPoint] {
        var out: [CGPoint] = []
        var last: CGPoint?
        var cur = CGPoint.zero, startPt = CGPoint.zero
        func add(_ p: CGPoint) {
            if let l = last {
                let d = hypot(p.x - l.x, p.y - l.y)
                if d < spacing { return }
                let n = Int(d / spacing)
                for i in 1..<max(n, 1) {
                    let f: CGFloat = CGFloat(i) / CGFloat(n)
                    let x: CGFloat = l.x + (p.x - l.x) * f
                    let y: CGFloat = l.y + (p.y - l.y) * f
                    out.append(CGPoint(x: x, y: y))
                }
            }
            out.append(p); last = p
        }
        path.applyWithBlock { el in
            let e = el.pointee
            switch e.type {
            case .moveToPoint: cur = e.points[0]; startPt = cur; add(cur)
            case .addLineToPoint: cur = e.points[0]; add(cur)
            case .addQuadCurveToPoint:
                let c = e.points[0], p = e.points[1]
                for i in 1...12 { add(curve(cur, c, p, at: CGFloat(i) / 12)) }
                cur = p
            case .addCurveToPoint:
                let c1 = e.points[0], c2 = e.points[1], p = e.points[2]
                for i in 1...12 {
                    // A cubic curve is two quadratic ones blended.
                    let t: CGFloat = CGFloat(i) / 12
                    let a = curve(cur, c1, c2, at: t), b = curve(c1, c2, p, at: t)
                    let x: CGFloat = a.x + (b.x - a.x) * t
                    let y: CGFloat = a.y + (b.y - a.y) * t
                    add(CGPoint(x: x, y: y))
                }
                cur = p
            case .closeSubpath: add(startPt); cur = startPt
            @unknown default: break
            }
        }
        return out
    }

    static func length(_ pts: [CGPoint]) -> CGFloat {
        zip(pts, pts.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
    }

    /// Seconds to draw a stroke this long: unhurried on short marks, never sluggish on long ones.
    static func drawTime(_ pts: [CGPoint]) -> Double {
        min(1.05, 0.42 + Double(length(pts)) / 2200)
    }

    /// The filled outline of a pen stroke along `pts`: full width in the middle, tapering at both ends
    /// (thin start, finer tail), like a felt tip lifting off the screen.
    static func taperedOutline(_ pts: [CGPoint], width: CGFloat) -> CGPath {
        let path = CGMutablePath()
        guard pts.count > 2 else { return path }
        let total = max(length(pts), 1)
        var left: [CGPoint] = [], right: [CGPoint] = []
        var run: CGFloat = 0
        for i in 0..<pts.count {
            if i > 0 { run += hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y) }
            let a = pts[max(0, i - 1)], b = pts[min(pts.count - 1, i + 1)]
            let tx = b.x - a.x, ty = b.y - a.y
            let tl = max(hypot(tx, ty), 0.0001)
            let nx = -ty / tl, ny = tx / tl
            let f = run / total
            let inT = min(1, f / 0.07), outT = min(1, (1 - f) / 0.16)
            let ease = { (x: CGFloat) in x * x * (3 - 2 * x) }
            let w = width / 2 * (0.35 + 0.65 * ease(inT)) * (0.18 + 0.82 * ease(outT))
            left.append(CGPoint(x: pts[i].x + nx * w, y: pts[i].y + ny * w))
            right.append(CGPoint(x: pts[i].x - nx * w, y: pts[i].y - ny * w))
        }
        path.addLines(between: left + right.reversed())
        path.closeSubpath()
        return path
    }
}

/// Click-through, full-screen windows that draw marks in an agent's colour: shape-fitted pen loops,
/// boxes, underlines and arrows, each drawn on like a felt-tip pen, with a glass label beside it.
/// One controller per agent.
@MainActor
final class OverlayController {
    private var hosts: [CGDirectDisplayID: (window: NSWindow, view: MarksView, bounds: CGRect, scale: CGFloat)] = [:]
    var color: NSColor = .controlAccentColor
    /// Bumped on every clear, so a delayed clear from an earlier drawing can't wipe a newer one.
    private(set) var generation = 0

    /// Clears after `seconds`, unless something newer has been drawn since.
    func clear(after seconds: Double) {
        let g = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.generation == g else { return }
            self.clear()
        }
    }

    /// Fades the marks out. The windows stay (empty and see-through) so the next drawing shows at once:
    /// a brand-new window takes the window server a moment to put on screen, long enough for a
    /// stroke to finish unseen and then pop in whole.
    func clear() {
        generation += 1
        let g = generation
        for (id, h) in hosts where !fading.contains(id) {
            fading.insert(id)
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.35; h.window.animator().alphaValue = 0 },
                                                 completionHandler: { [weak self] in MainActor.assumeIsolated {
                guard let self, self.generation == g, self.fading.contains(id) else { return }
                h.view.wipe()
            } })
        }
    }

    private var fading: Set<CGDirectDisplayID> = []
    /// When each display's window was created: the window server needs a moment to show a new one.
    private var born: [CGDirectDisplayID: CFTimeInterval] = [:]
    private static let showLag = 0.3

    /// Puts the overlay window up early (empty) on the display under `p`, so it is already on screen
    /// when a mark starts drawing there.
    func prepare(near p: CGPoint) { _ = host(for: p) }

    /// Where the pen starts drawing a mark (global points), so a pointer can be there first.
    static func penStart(_ m: ResolvedMark) -> CGPoint? {
        switch m.kind {
        case .note: return nil
        case .ring: return m.rect.origin
        case .box: return PenShape.box(around: m.rect).first
        case .circle: return PenShape.loop(around: m.rect).first
        case .underline: return PenShape.underline(m.rect).first
        case .arrow: return m.rect.origin
        }
    }

    /// Shows all marks at once, drawn one after another.
    func show(_ marks: [ResolvedMark]) {
        clear()
        var delay = 0.0
        for m in marks {
            if let trace = add(m, delay: delay) { delay += trace.duration * 0.6 + 0.12 }
        }
    }

    /// Adds one mark (without clearing the others), starting to draw it after `delay` seconds.
    /// Returns the pen's path in global points so a pointer can trace it in step.
    /// With `driven`, the ink is revealed only through the returned trace's `progress`, in step with a pointer.
    @discardableResult
    func add(_ m: ResolvedMark, delay: Double = 0, driven: Bool = false) -> PenTrace? {
        let probe: CGPoint
        switch m.kind {
        case .note: probe = CGEvent(source: nil)?.location ?? .zero
        case .arrow: probe = m.end ?? m.rect.origin
        default: probe = CGPoint(x: m.rect.midX, y: m.rect.midY)
        }
        guard let h = host(for: probe) else { return nil }
        // A timed stroke on a window that was only just created would run while it is still hidden,
        // then pop in whole: hold it until the window is up.
        var delay = delay
        var did = CGMainDisplayID(), n: UInt32 = 0
        CGGetDisplaysWithPoint(probe, 1, &did, &n)
        if !driven, let t = born[n == 0 ? CGMainDisplayID() : did] {
            delay += max(0, Self.showLag - (CACurrentMediaTime() - t))
        }
        let b = h.bounds
        let local = { (p: CGPoint) in CGPoint(x: p.x - b.minX, y: p.y - b.minY) }
        let global = { (p: CGPoint) in CGPoint(x: p.x + b.minX, y: p.y + b.minY) }
        let r = CGRect(origin: local(m.rect.origin), size: m.rect.size)
        let view = h.view
        var pen: [CGPoint] = []
        var labelBox = CGRect(origin: r.origin, size: .zero)
        let duration: Double
        switch m.kind {
        case .note:
            view.addLabel(m.label ?? "", avoiding: CGRect(x: b.width / 2 - 120, y: 40, width: 240, height: 1), delay: delay, scale: h.scale)
            return nil
        case .ring:
            duration = view.addRing(at: r.origin, delay: delay)
            labelBox = CGRect(x: r.origin.x - 22, y: r.origin.y - 22, width: 44, height: 44)
        case .box:
            pen = PenShape.box(around: r)
            duration = view.addPen(pen, width: 3, fill: true, delay: delay, driven: driven)
            labelBox = r.insetBy(dx: -8, dy: -8)
        case .circle:
            pen = PenShape.loop(around: r)
            duration = view.addPen(pen, width: 4.2, fill: false, delay: delay, driven: driven)
            labelBox = pen.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        case .underline:
            pen = PenShape.underline(r)
            duration = view.addPen(pen, width: 4, fill: false, delay: delay, driven: driven)
            labelBox = r.union(CGRect(origin: pen.last ?? r.origin, size: .zero))
        case .arrow:
            let (shaft, head) = PenShape.arrow(from: r.origin, to: local(m.end ?? m.rect.origin))
            pen = shaft
            let d1 = view.addPen(shaft, width: 4.2, fill: false, delay: delay, driven: driven)
            let d2 = view.addPen(head, width: 4.2, fill: false, delay: delay + d1 * 0.9, taper: false, driven: driven, from: 0.85)
            duration = d1 * 0.9 + d2
            labelBox = CGRect(origin: r.origin, size: .zero).insetBy(dx: -10, dy: -10)
        }
        if let label = m.label, !label.isEmpty {
            view.addLabel(label, avoiding: labelBox, delay: delay + duration * 0.75, scale: h.scale)
        }
        let inks = view.takeDriven()
        let progress: ((Double) -> Void)? = inks.isEmpty ? nil : { e in MarksView.reveal(inks, at: e) }
        return pen.isEmpty ? nil : PenTrace(points: pen.map(global), duration: duration, progress: progress)
    }

    private func host(for p: CGPoint) -> (window: NSWindow, view: MarksView, bounds: CGRect, scale: CGFloat)? {
        var id = CGMainDisplayID(), count: UInt32 = 0
        CGGetDisplaysWithPoint(p, 1, &id, &count)
        if count == 0 { id = CGMainDisplayID() }
        let bounds = CGDisplayBounds(id)
        if let h = hosts[id] {
            if h.bounds == bounds {
                if fading.remove(id) != nil {
                    // Reused after a clear: drop the old marks now rather than when the fade ends.
                    h.view.wipe()
                    NSAnimationContext.runAnimationGroup({ $0.duration = 0; h.window.animator().alphaValue = 1 })
                    h.window.alphaValue = 1
                }
                return h
            }
            h.window.orderOut(nil)
            hosts[id] = nil
            fading.remove(id)
        }
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }) else { return nil }
        let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.isReleasedWhenClosed = false
        let view = MarksView(frame: NSRect(origin: .zero, size: screen.frame.size), color: color)
        window.contentView = view
        window.setFrame(screen.frame, display: false)
        if !Config.noOverlay { window.orderFrontRegardless() }
        let h = (window, view, bounds, screen.backingScaleFactor)
        hosts[id] = h
        born[id] = CACurrentMediaTime()
        return h
    }
}

final class MarksView: NSView {
    override var isFlipped: Bool { true }
    private let color: NSColor

    init(frame: NSRect, color: NSColor) {
        self.color = color
        super.init(frame: frame)
        wantsLayer = true
        layerUsesCoreImageFilters = true
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Masks of strokes added with `driven`, waiting to be handed to their pointer, each with the
    /// point in the trace (0...1) where it starts.
    private var pending: [(CAShapeLayer, Double)] = []
    func takeDriven() -> [(CAShapeLayer, Double)] { defer { pending = [] }; return pending }

    static func reveal(_ inks: [(CAShapeLayer, Double)], at e: Double) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (mask, start) in inks {
            mask.strokeEnd = CGFloat(max(0, min(1, (e - start) / max(1 - start, 0.0001))))
        }
        CATransaction.commit()
    }

    /// Removes every mark.
    func wipe() {
        pending = []
        layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
        subviews.forEach { $0.removeFromSuperview() }
    }

    private func anim(_ key: String, from: Any?, to: Any?, dur: Double, delay: Double, timing: CAMediaTimingFunction = PenEase.timing) -> CABasicAnimation {
        let a = CABasicAnimation(keyPath: key)
        a.fromValue = from
        a.toValue = to
        a.duration = dur
        a.beginTime = CACurrentMediaTime() + delay
        a.fillMode = .both
        a.isRemovedOnCompletion = false
        a.timingFunction = timing
        return a
    }

    /// A felt-tip stroke along `pts`, revealed from its start like a pen drawing it. Returns its draw time.
    @discardableResult
    func addPen(_ pts: [CGPoint], width: CGFloat, fill: Bool, delay: Double, taper: Bool = true,
                driven: Bool = false, from start: Double = 0) -> Double {
        guard pts.count > 1 else { return 0 }
        let dur = PenShape.drawTime(pts)
        let center = CGMutablePath()
        center.addLines(between: pts)

        if fill {
            // A faint wash inside a box, after the outline is mostly drawn.
            let wash = CAShapeLayer()
            wash.path = center
            wash.fillColor = color.withAlphaComponent(0.09).cgColor
            wash.strokeColor = nil
            wash.opacity = 0
            wash.add(anim("opacity", from: 0, to: 1, dur: 0.35, delay: delay + dur * 0.7, timing: CAMediaTimingFunction(name: .easeOut)), forKey: "in")
            layer?.addSublayer(wash)
        }

        let ink = CAShapeLayer()
        if taper {
            ink.path = PenShape.taperedOutline(pts, width: width)
            ink.fillColor = color.cgColor
            ink.strokeColor = nil
        } else {
            ink.path = center
            ink.fillColor = nil
            ink.strokeColor = color.cgColor
            ink.lineWidth = width * 0.85
            ink.lineCap = .round
            ink.lineJoin = .round
        }
        // A soft glow in its own colour plus a faint contact shadow, so it sits on any background.
        ink.shadowColor = color.blended(withFraction: 0.35, of: .black)?.cgColor ?? NSColor.black.cgColor
        ink.shadowOpacity = 0.45
        ink.shadowRadius = 5
        ink.shadowOffset = CGSize(width: 0, height: 1)

        // Reveal: a wide stroke along the centreline masks the ink in, from the pen's start.
        let mask = CAShapeLayer()
        mask.path = center
        mask.fillColor = nil
        mask.strokeColor = NSColor.white.cgColor
        mask.lineWidth = width * 2 + 8
        mask.lineCap = .round
        mask.lineJoin = .round
        mask.strokeEnd = 0
        if driven {
            pending.append((mask, start))
        } else {
            mask.add(anim("strokeEnd", from: 0, to: 1, dur: dur, delay: delay), forKey: "draw")
        }
        ink.mask = mask
        layer?.addSublayer(ink)
        return dur
    }

    /// A point mark: a ring that settles in with a soft pulse, then one slow ripple outward.
    @discardableResult
    func addRing(at p: CGPoint, delay: Double) -> Double {
        let r: CGFloat = 17
        let ring = CAShapeLayer()
        ring.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: r * 2, height: r * 2), transform: nil)
        ring.position = p
        ring.fillColor = color.withAlphaComponent(0.14).cgColor
        ring.strokeColor = color.cgColor
        ring.lineWidth = 3
        ring.shadowColor = color.cgColor
        ring.shadowOpacity = 0.5
        ring.shadowRadius = 6
        ring.shadowOffset = .zero
        let spring = CASpringAnimation(keyPath: "transform.scale")
        spring.fromValue = 0.4
        spring.toValue = 1
        spring.stiffness = 260
        spring.damping = 18
        spring.duration = spring.settlingDuration
        spring.beginTime = CACurrentMediaTime() + delay
        spring.fillMode = .both
        spring.isRemovedOnCompletion = false
        ring.add(spring, forKey: "in")
        ring.add(anim("opacity", from: 0, to: 1, dur: 0.18, delay: delay), forKey: "o")
        layer?.addSublayer(ring)

        let ripple = CAShapeLayer()
        ripple.path = ring.path
        ripple.position = p
        ripple.fillColor = nil
        ripple.strokeColor = color.cgColor
        ripple.lineWidth = 2
        ripple.opacity = 0
        let grow = anim("transform.scale", from: 1, to: 2.1, dur: 1.4, delay: delay + 0.25, timing: CAMediaTimingFunction(name: .easeOut))
        let fade = anim("opacity", from: 0.7, to: 0, dur: 1.4, delay: delay + 0.25, timing: CAMediaTimingFunction(name: .easeOut))
        grow.repeatCount = 3; fade.repeatCount = 3
        grow.isRemovedOnCompletion = true; fade.isRemovedOnCompletion = true
        ripple.add(grow, forKey: "g")
        ripple.add(fade, forKey: "f")
        layer?.addSublayer(ripple)
        return 0.35
    }

    /// A glass label beside a mark, placed where it doesn't cover what's marked (below-right, else
    /// above, else to the side), rising in with a soft blur.
    func addLabel(_ text: String, avoiding box: CGRect, delay: Double, scale: CGFloat) {
        guard !text.isEmpty else { return }
        let font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        let size = (text as NSString).size(withAttributes: [.font: font])
        let padX: CGFloat = 12, padY: CGFloat = 7
        let w = ceil(size.width) + padX * 2, h = ceil(size.height) + padY * 2
        let gap: CGFloat = 10
        // Above first: the pointer's caption card opens below and to the right of the pointer,
        // so a label below the mark landed on top of it.
        let candidates = [
            CGPoint(x: box.midX - w / 2, y: box.minY - gap - h),
            CGPoint(x: box.midX - w / 2, y: box.maxY + gap),
            CGPoint(x: box.maxX + gap, y: box.midY - h / 2),
            CGPoint(x: box.minX - gap - w, y: box.midY - h / 2),
        ]
        let inside = bounds.insetBy(dx: 8, dy: 8)
        var origin = candidates.first { inside.contains(CGRect(origin: $0, size: CGSize(width: w, height: h))) } ?? candidates[0]
        origin.x = min(max(inside.minX, origin.x), inside.maxX - w)
        origin.y = min(max(inside.minY, origin.y), inside.maxY - h)

        let pill = CALayer()
        pill.frame = CGRect(origin: origin, size: CGSize(width: w, height: h))
        pill.backgroundColor = color.blended(withFraction: 0.12, of: .black)?.cgColor ?? color.cgColor
        pill.cornerRadius = h / 2
        pill.cornerCurve = .continuous
        pill.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        pill.borderWidth = 0.75
        pill.shadowColor = NSColor.black.cgColor
        pill.shadowOpacity = 0.22
        pill.shadowRadius = 10
        pill.shadowOffset = CGSize(width: 0, height: 3)

        let t = CATextLayer()
        t.string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
        t.frame = CGRect(x: padX, y: padY - 0.5, width: ceil(size.width) + 2, height: ceil(size.height) + 1)
        t.contentsScale = scale
        pill.addSublayer(t)
        pill.opacity = 0
        layer?.addSublayer(pill)

        let ease = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
        pill.add(anim("opacity", from: 0, to: 1, dur: 0.3, delay: delay, timing: ease), forKey: "o")
        pill.add(anim("transform.translation.y", from: 6, to: 0, dur: 0.45, delay: delay, timing: ease), forKey: "y")
        pill.add(anim("transform.scale", from: 0.94, to: 1, dur: 0.45, delay: delay, timing: ease), forKey: "s")
        if let blur = CIFilter(name: "CIGaussianBlur") {
            blur.name = "blur"
            blur.setValue(0, forKey: kCIInputRadiusKey)
            pill.filters = [blur]
            pill.add(anim("filters.blur.inputRadius", from: 6, to: 0, dur: 0.4, delay: delay, timing: ease), forKey: "b")
        }
    }
}
