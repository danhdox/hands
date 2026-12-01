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

/// Click-through, full-screen windows that draw marks: rings, boxes, hand-drawn circles,
/// underlines and arrows, each stroked on like a pen. One controller per agent, in its colour.
@MainActor
final class OverlayController {
    private var windows: [NSWindow] = []
    var color: NSColor = .controlAccentColor

    func clear() {
        for w in windows { w.orderOut(nil) }
        windows.removeAll()
    }

    func show(_ marks: [ResolvedMark]) {
        clear()
        guard !marks.isEmpty else { return }
        let mouse = CGEvent(source: nil)?.location ?? .zero

        for screen in NSScreen.screens {
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            let bounds = CGDisplayBounds(CGDirectDisplayID(num.uint32Value))
            let onThis = marks.filter { m in
                switch m.kind {
                case .note: return bounds.contains(mouse)
                case .arrow: return bounds.contains(m.rect.origin) || bounds.contains(m.end ?? .zero)
                default: return bounds.intersects(m.rect.insetBy(dx: -1, dy: -1))
                }
            }
            guard !onThis.isEmpty else { continue }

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
            window.orderFrontRegardless()
            windows.append(window)

            let scale = screen.backingScaleFactor
            let local = { (p: CGPoint) in CGPoint(x: p.x - bounds.minX, y: p.y - bounds.minY) }
            for (i, m) in onThis.enumerated() {
                let delay = Double(i) * 0.18
                let r = CGRect(origin: local(m.rect.origin), size: m.rect.size)
                switch m.kind {
                case .note:
                    view.addLabel(m.label ?? "", near: CGPoint(x: bounds.width / 2 - 100, y: 60), scale: scale)
                    continue
                case .ring: view.addRing(at: r.origin, delay: delay)
                case .box: view.addBox(r, delay: delay)
                case .circle: view.addCircle(around: r, delay: delay)
                case .underline: view.addUnderline(r, delay: delay)
                case .arrow: view.addArrow(from: r.origin, to: local(m.end ?? m.rect.origin), delay: delay)
                }
                if let label = m.label, !label.isEmpty {
                    let a = local(m.anchor)
                    view.addLabel(label, near: m.kind == .ring || m.kind == .arrow ? a : CGPoint(x: r.midX, y: r.maxY), scale: scale)
                }
            }
        }
    }
}

final class MarksView: NSView {
    override var isFlipped: Bool { true }
    private let color: NSColor

    init(frame: NSRect, color: NSColor) {
        self.color = color
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    private func stroke(_ path: CGPath, width: CGFloat = 3.5, fill: NSColor? = nil, delay: Double, duration: Double = 0.45) -> CAShapeLayer {
        let l = CAShapeLayer()
        l.path = path
        l.strokeColor = color.cgColor
        l.fillColor = (fill ?? .clear).cgColor
        l.lineWidth = width
        l.lineCap = .round
        l.lineJoin = .round
        l.shadowColor = NSColor.black.cgColor
        l.shadowOpacity = 0.25
        l.shadowRadius = 3
        l.shadowOffset = .zero
        layer?.addSublayer(l)
        let draw = CABasicAnimation(keyPath: "strokeEnd")
        draw.fromValue = 0
        draw.toValue = 1
        draw.duration = duration
        draw.beginTime = CACurrentMediaTime() + delay
        draw.fillMode = .backwards
        draw.timingFunction = CAMediaTimingFunction(name: .easeOut)
        l.add(draw, forKey: "draw")
        return l
    }

    func addRing(at p: CGPoint, delay: Double = 0) {
        let r: CGFloat = 20
        let ring = stroke(CGPath(ellipseIn: CGRect(x: -r, y: -r, width: r * 2, height: r * 2), transform: nil),
                          width: 3, fill: color.withAlphaComponent(0.16), delay: delay, duration: 0.3)
        ring.position = p
        let pulse = CABasicAnimation(keyPath: "transform.scale")
        pulse.fromValue = 1.0
        pulse.toValue = 1.35
        pulse.duration = 0.8
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        ring.add(pulse, forKey: "pulse")
    }

    func addBox(_ r: CGRect, delay: Double = 0) {
        _ = stroke(CGPath(roundedRect: r.insetBy(dx: -5, dy: -5), cornerWidth: 8, cornerHeight: 8, transform: nil),
                   width: 3, fill: color.withAlphaComponent(0.08), delay: delay)
    }

    /// A loose, slightly overlapping loop, like circling something with a pen.
    func addCircle(around r: CGRect, delay: Double = 0) {
        let c = CGPoint(x: r.midX, y: r.midY)
        let rx = r.width / 2 + 14, ry = r.height / 2 + 12
        let path = CGMutablePath()
        let start = -2.6, sweep = 2 * Double.pi + 0.45
        for i in 0...64 {
            let t = start + sweep * Double(i) / 64
            let wobble = 1 + 0.035 * sin(t * 3)
            let p = CGPoint(x: c.x + rx * wobble * cos(t), y: c.y + ry * wobble * sin(t))
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        _ = stroke(path, width: 3.5, delay: delay, duration: 0.6)
    }

    func addUnderline(_ r: CGRect, delay: Double = 0) {
        let path = CGMutablePath()
        let y = r.maxY + 4
        path.move(to: CGPoint(x: r.minX - 2, y: y + 1))
        path.addQuadCurve(to: CGPoint(x: r.maxX + 2, y: y - 1), control: CGPoint(x: r.midX, y: y + 3))
        _ = stroke(path, width: 3.5, delay: delay, duration: 0.4)
    }

    func addArrow(from a: CGPoint, to b: CGPoint, delay: Double = 0) {
        let path = CGMutablePath()
        let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        let dx = b.x - a.x, dy = b.y - a.y
        let bend = CGPoint(x: mid.x - dy * 0.12, y: mid.y + dx * 0.12)
        path.move(to: a)
        path.addQuadCurve(to: b, control: bend)
        let angle = atan2(b.y - bend.y, b.x - bend.x)
        let head: CGFloat = 14
        path.move(to: CGPoint(x: b.x - head * cos(angle - 0.45), y: b.y - head * sin(angle - 0.45)))
        path.addLine(to: b)
        path.addLine(to: CGPoint(x: b.x - head * cos(angle + 0.45), y: b.y - head * sin(angle + 0.45)))
        _ = stroke(path, width: 3.5, delay: delay, duration: 0.55)
    }

    func addLabel(_ text: String, near anchor: CGPoint, scale: CGFloat) {
        let font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        let size = (text as NSString).size(withAttributes: [.font: font])
        let padX: CGFloat = 12, padY: CGFloat = 7
        let w = size.width + padX * 2, h = size.height + padY * 2
        var origin = CGPoint(x: anchor.x + 26, y: anchor.y + 22)
        origin.x = min(max(8, origin.x), bounds.width - w - 8)
        origin.y = min(max(8, origin.y), bounds.height - h - 8)

        let bg = CALayer()
        bg.frame = CGRect(origin: origin, size: CGSize(width: w, height: h))
        bg.backgroundColor = color.cgColor
        bg.cornerRadius = h / 2
        bg.cornerCurve = .continuous
        bg.shadowColor = NSColor.black.cgColor
        bg.shadowOpacity = 0.25
        bg.shadowRadius = 6
        bg.shadowOffset = .zero

        let t = CATextLayer()
        t.string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
        t.frame = CGRect(x: padX, y: padY - 1, width: size.width + 2, height: size.height + 2)
        t.contentsScale = scale
        bg.addSublayer(t)
        layer?.addSublayer(bg)

        let pop = CABasicAnimation(keyPath: "opacity")
        pop.fromValue = 0
        pop.toValue = 1
        pop.duration = 0.25
        bg.add(pop, forKey: "pop")
    }
}
