import AppKit
import QuartzCore

/// Short, click-through visuals that confirm what an agent just did: a scan across the window it
/// looked at, a ring where it clicked, a trail where it dragged,
/// chevrons for a scroll. They sit just under the agent pointers and never take input.
@MainActor
final class ActionFX {
    static let shared = ActionFX()
    private var hosts: [CGDirectDisplayID: (window: NSWindow, view: NSView, bounds: CGRect)] = [:]

    /// The layer to draw in for a global (top-left origin) point, and that display's bounds.
    private func host(for p: CGPoint) -> (layer: CALayer, bounds: CGRect)? {
        var id = CGMainDisplayID(), count: UInt32 = 0
        CGGetDisplaysWithPoint(p, 1, &id, &count)
        if count == 0 { id = CGMainDisplayID() }
        let bounds = CGDisplayBounds(id)
        if let h = hosts[id], h.bounds == bounds { return (h.view.layer!, bounds) }
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }) else { return nil }
        let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)   // just under the pointers
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        w.isReleasedWhenClosed = false
        let v = FlippedView(frame: NSRect(origin: .zero, size: screen.frame.size))
        v.wantsLayer = true
        w.contentView = v
        w.setFrame(screen.frame, display: false)
        if !Config.noOverlay { w.orderFrontRegardless() }
        hosts[id] = (w, v, bounds)
        return (v.layer!, bounds)
    }

    private func local(_ p: CGPoint, _ b: CGRect) -> CGPoint { CGPoint(x: p.x - b.minX, y: p.y - b.minY) }

    /// Adds a layer and removes it after `life` seconds.
    private func add(_ layer: CALayer, to host: CALayer, life: Double) {
        host.addSublayer(layer)
        DispatchQueue.main.asyncAfter(deadline: .now() + life) { layer.removeFromSuperlayer() }
    }

    private func anim(_ key: String, from: Any?, to: Any?, dur: Double, delay: Double = 0, ease: CAMediaTimingFunctionName = .easeOut) -> CABasicAnimation {
        let a = CABasicAnimation(keyPath: key)
        a.fromValue = from
        a.toValue = to
        a.duration = dur
        a.beginTime = CACurrentMediaTime() + delay
        a.fillMode = .both
        a.isRemovedOnCompletion = false
        a.timingFunction = CAMediaTimingFunction(name: ease)
        return a
    }

    /// An expanding ring where a click landed (two for a double-click).
    func ring(at p: CGPoint, color: NSColor, count: Int = 1) {
        guard let (layer, b) = host(for: p) else { return }
        // With Reduce Motion on, the ring appears at full size and only fades.
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for i in 0..<count {
            // Sized to the pointer: a bigger, slower ring read as heavier than the click it marks.
            let r: CGFloat = 20
            let ring = CAShapeLayer()
            ring.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r), transform: nil)
            ring.position = local(p, b)
            ring.fillColor = color.withAlphaComponent(0.12).cgColor
            ring.strokeColor = color.cgColor
            ring.lineWidth = 2
            ring.opacity = 0
            let d = Double(i) * 0.13
            if !still { ring.add(anim("transform.scale", from: 0.25, to: 1, dur: 0.36, delay: d), forKey: "s") }
            ring.add(anim("opacity", from: 0.95, to: 0, dur: 0.36, delay: d, ease: .easeIn), forKey: "o")
            add(ring, to: layer, life: 0.6 + d)
        }
    }

    /// A light sweep across a window the agent is reading.
    func scan(_ rect: CGRect, color: NSColor) {
        guard let (layer, b) = host(for: CGPoint(x: rect.midX, y: rect.midY)) else { return }
        let r = CGRect(origin: local(rect.origin, b), size: rect.size).insetBy(dx: -3, dy: -3)
        let group = CALayer()
        group.frame = r
        group.cornerRadius = 12
        group.masksToBounds = true
        group.borderColor = color.withAlphaComponent(0.85).cgColor
        group.borderWidth = 2
        group.backgroundColor = color.withAlphaComponent(0.04).cgColor
        let band = CAGradientLayer()
        let bandH: CGFloat = min(140, r.height * 0.35)
        band.frame = CGRect(x: 0, y: -bandH, width: r.width, height: bandH)
        band.colors = [color.withAlphaComponent(0).cgColor, color.withAlphaComponent(0.16).cgColor, color.withAlphaComponent(0).cgColor]
        group.addSublayer(band)
        band.add(anim("position.y", from: -bandH / 2, to: r.height + bandH / 2, dur: 0.85, delay: 0.1, ease: .easeInEaseOut), forKey: "sweep")
        group.add(anim("opacity", from: 0, to: 1, dur: 0.18), forKey: "in")
        group.add(anim("opacity", from: 1, to: 0, dur: 0.3, delay: 1.05, ease: .easeIn), forKey: "out")
        add(group, to: layer, life: 1.45)
    }

    /// Chevrons drifting in the scroll direction.
    func scroll(at p: CGPoint, down: Bool, color: NSColor) {
        guard let (layer, b) = host(for: p) else { return }
        let o = local(p, b)
        for i in 0..<3 {
            let c = CAShapeLayer()
            let path = CGMutablePath()
            let dir: CGFloat = down ? 1 : -1
            path.move(to: CGPoint(x: -9, y: -4 * dir))
            path.addLine(to: CGPoint(x: 0, y: 4 * dir))
            path.addLine(to: CGPoint(x: 9, y: -4 * dir))
            c.path = path
            c.fillColor = nil
            c.strokeColor = color.cgColor
            c.lineWidth = 3
            c.lineCap = .round
            c.lineJoin = .round
            c.position = CGPoint(x: o.x + 30, y: o.y + 34 + CGFloat(i) * 10 * dir)
            c.opacity = 0
            let d = Double(i) * 0.08
            c.add(anim("position.y", from: c.position.y, to: c.position.y + 18 * dir, dur: 0.5, delay: d), forKey: "m")
            c.add(anim("opacity", from: 0.9, to: 0, dur: 0.5, delay: d, ease: .easeIn), forKey: "o")
            add(c, to: layer, life: 0.8)
        }
    }

    /// A line drawn from where a drag started to where it lands, following the pointer.
    func dragTrail(from a: CGPoint, to z: CGPoint, color: NSColor, duration: Double) {
        guard let (layer, b) = host(for: a) else { return }
        let la = local(a, b), lz = local(z, b)
        let path = CGMutablePath()
        path.move(to: la)
        path.addLine(to: lz)
        let line = CAShapeLayer()
        line.path = path
        line.strokeColor = color.withAlphaComponent(0.75).cgColor
        line.fillColor = nil
        line.lineWidth = 2.5
        line.lineCap = .round
        line.lineDashPattern = [7, 6]
        line.add(anim("strokeEnd", from: 0, to: 1, dur: duration, ease: .easeInEaseOut), forKey: "draw")
        line.add(anim("opacity", from: 1, to: 0, dur: 0.3, delay: duration + 0.5, ease: .easeIn), forKey: "out")
        add(line, to: layer, life: duration + 0.9)
        // where it was picked up
        let dot = CAShapeLayer()
        dot.path = CGPath(ellipseIn: CGRect(x: -6, y: -6, width: 12, height: 12), transform: nil)
        dot.position = la
        dot.fillColor = color.cgColor
        dot.strokeColor = NSColor.white.cgColor
        dot.lineWidth = 2
        dot.add(anim("transform.scale", from: 0.3, to: 1, dur: 0.18), forKey: "in")
        dot.add(anim("opacity", from: 1, to: 0, dur: 0.3, delay: duration + 0.5, ease: .easeIn), forKey: "out")
        add(dot, to: layer, life: duration + 0.9)
    }

    /// Readable keycap text for a combo like "cmd+shift+s".
    static func keycapText(_ combo: String) -> String {
        let names: [String: String] = [
            "cmd": "⌘", "command": "⌘", "shift": "⇧", "opt": "⌥", "option": "⌥", "alt": "⌥", "ctrl": "⌃", "control": "⌃",
            "return": "↩", "enter": "↩", "escape": "esc", "esc": "esc", "tab": "⇥", "delete": "⌫", "backspace": "⌫",
            "forwarddelete": "⌦", "left": "←", "right": "→", "up": "↑", "down": "↓", "space": "Space",
            "pageup": "⇞", "pagedown": "⇟", "home": "↖", "end": "↘",
        ]
        let parts = combo.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        return parts.map { names[$0] ?? $0.uppercased() }.joined(separator: parts.count > 1 && parts.allSatisfy { $0.count == 1 || names[$0] != nil } ? "" : " ")
    }
}

private final class FlippedView: NSView { override var isFlipped: Bool { true } }

/// Shows, on screen, what an agent is about to do and has done, so the user can follow it
/// while it works in the background. Used by Hands' own agents and by agents using Hands as a tool.
@MainActor
enum ActionFeedback {
    /// Moves the agent's pointer to where the action lands and shows the matching visual.
    /// Returns the visible point, if the target is on screen.
    /// `fast` is for callers that would rather finish sooner than be easy to follow: the visuals
    /// still show, but the action barely waits for them.
    @discardableResult
    static func before(_ a: Action, ctx: ActionContext, cursor: AgentCursor, color: NSColor, label: String,
                       fast: Bool = false) async throws -> CGPoint? {
        let visible = Windows.find(ctx.windowID ?? 0)?.onScreen ?? (ctx.windowID == nil)
        let frame = ctx.windowID.flatMap { Windows.find($0)?.frame }
        let textSpot = TextFormat.pointerSpot(a, ctx: ctx).flatMap { p in frame.map { $0.contains(p) } == false ? nil : p }
        guard visible, let t = textSpot ?? ActionRunner.target(of: a, in: ctx) ?? windowAnchor(ctx) else {
            cursor.hide()
            return nil
        }
        cursor.move(to: t)
        // The pointer floats above every window, so name the app when it is behind another one there.
        // Otherwise it looks like the agent is clicking whatever is in front.
        if let id = ctx.windowID, let w = Windows.find(id), let front = Windows.covering(id, pid: ctx.pid, at: t) {
            cursor.say("\(label) in \(w.app) (behind \(front))")
        } else {
            cursor.say(label)
        }
        // Let the pointer get there before the action lands, so people see where it acts
        // instead of the result appearing first and the pointer arriving after. A glide can run to
        // 0.85 s times the user's glide setting, so wait for all of it plus a moment to settle;
        // the cap only guards against a long trace holding the action up.
        let arrival = cursor.arrival
        let wait = fast ? min(arrival, 0.12)
                        : (arrival > 0 ? min(arrival + 0.04, 1.2 * max(1, Config.pointerGlide)) : 0)
        if wait > 0.03 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        switch a.type {
        case "click", "right_click":
            cursor.tap(); ActionFX.shared.ring(at: t, color: color)
        case "double_click":
            cursor.tap(); ActionFX.shared.ring(at: t, color: color, count: 2)
        case "drag":
            if let z = ActionRunner.dragTarget(of: a, in: ctx) {
                cursor.grab(true)
                ActionFX.shared.dragTrail(from: t, to: z, color: color, duration: 0.4)
                cursor.move(to: z)
            }
        case "type", "set_value":
            // The text lands as the pointer finishes "typing" it, not before.
            cursor.typeOut(a.text ?? "")
            let typing = AgentCursor.typeOutTime(a.text ?? "")
            try await Task.sleep(nanoseconds: UInt64((fast ? min(typing, 0.15) : typing) * 1_000_000_000))
        case "select", "format":
            // Long enough to read "Selecting…" / "Making it bold" before it happens.
            try await Task.sleep(nanoseconds: fast ? 50_000_000 : 300_000_000)
        case "scroll":
            ActionFX.shared.scroll(at: t, down: (a.dy ?? 3) >= 0, color: color)
        default: break   // keys and menus are named in the card; no extra chip by the badge
        }
        return t
    }

    /// Closes the visual: lets go after a drag, and marks a failure.
    static func after(_ a: Action, at point: CGPoint?, ctx: ActionContext, cursor: AgentCursor, color: NSColor, error: String?) {
        if a.type == "drag" {
            cursor.grab(false)
            if let z = ActionRunner.dragTarget(of: a, in: ctx) { ActionFX.shared.ring(at: z, color: color) }
        }
        if let error { cursor.say("Couldn't: \(error)") }
    }

    /// Where to show an action with no point of its own (a key press, typing into focused field, a menu):
    /// prefers the focused element/sheet inside the target window, else the window's upper-center.
    static func windowAnchor(_ ctx: ActionContext) -> CGPoint? {
        if let focused = AXSnapshot.focusedElement(pid: ctx.pid),
           let f = AXSnapshot.windowFrameOf(focused), f.width > 4, f.height > 4,
           ActionRunner.inTargetWindow(f, ctx) {
            return CGPoint(x: f.midX, y: f.midY)
        }
        guard let id = ctx.windowID, let w = Windows.find(id) else { return nil }
        return CGPoint(x: w.frame.midX, y: w.frame.minY + min(90, w.frame.height / 4))
    }

    /// Words for what an action does, for the pointer's card.
    static func label(for a: Action, in ctx: ActionContext) -> String {
        let item = a.element.flatMap { id in ctx.items.first { $0.id == id } }
        let target = item.map { $0.title.isEmpty ? $0.role : "\"\($0.title.prefix(28))\"" }
        switch a.type {
        case "click": return target.map { "Clicking \($0)" } ?? "Clicking"
        case "double_click": return target.map { "Double-clicking \($0)" } ?? "Double-clicking"
        case "right_click": return target.map { "Right-clicking \($0)" } ?? "Right-clicking"
        case "type", "set_value": return target.map { "Typing in \($0)" } ?? "Typing"
        case "drag": return target.map { "Dragging \($0)" } ?? "Dragging"
        case "key": return "Pressing \(ActionFX.keycapText(a.keys ?? ""))"
        case "menu": return "Choosing \((a.text ?? "").replacingOccurrences(of: ">", with: "›"))"
        case "scroll": return (a.dy ?? 3) >= 0 ? "Scrolling down" : "Scrolling up"
        case "wait": return "Waiting"
        case "select": return (a.text ?? "").isEmpty ? "Selecting all the text" : "Selecting \"\((a.text ?? "").prefix(40))\""
        case "format": return "Making it \(a.text ?? "bold")"
        default: return a.type.capitalized
        }
    }
}
