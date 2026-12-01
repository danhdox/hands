import AppKit
import Combine
import QuartzCore

/// One task the user gave Hands. Agents run side by side, each in its own window and colour,
/// with their own pointer on screen. They act in the background and share one history.
@MainActor
final class Agent: ObservableObject, Identifiable {
    enum Phase: Equatable { case thinking, working, waiting, done, failed, stopped }
    enum Outcome { case answer, question, finished, failed }

    let id: Int
    let task: String
    let color: NSColor
    let started = Date()
    @Published private(set) var phase: Phase = .thinking
    @Published private(set) var status = "Thinking"

    private(set) var pid: pid_t?
    private(set) var windowID: CGWindowID?
    private let brain = Brain()
    private let overlay = OverlayController()
    private let cursor: AgentCursor
    private var job: Task<Void, Never>?

    /// Called when the agent has something for the user: an answer, a question, or a result.
    var onReport: ((Agent, String, [ResolvedMark], Outcome) -> Void)?
    /// Short descriptions of the other running agents, for shared awareness.
    var others: (() -> [String])?

    static let palette: [NSColor] = [.controlAccentColor, .systemPink, .systemOrange, .systemGreen, .systemPurple, .systemTeal]

    init(id: Int, task: String, app: NSRunningApplication?) {
        self.id = id
        self.task = task
        color = Agent.palette[(id - 1) % Agent.palette.count]
        pid = app?.processIdentifier
        if let pid { windowID = Windows.front(of: pid)?.id }
        cursor = AgentCursor(color: color)
        overlay.color = color
    }

    var isActive: Bool { phase == .thinking || phase == .working || phase == .waiting }
    var summary: String { "#\(id): \(task) (\(phaseName))" }
    var phaseName: String {
        switch phase {
        case .thinking: return "thinking"
        case .working: return "working"
        case .waiting: return "waiting for you"
        case .done: return "done"
        case .failed: return "stopped with a problem"
        case .stopped: return "stopped"
        }
    }

    func start() {
        History.shared.add(.user, task, agent: id)
        run("The user said (speech transcript, may have errors): \(task)")
    }

    /// The user's answer to this agent's question; continues the same conversation.
    func answer(_ text: String) {
        History.shared.add(.user, text, agent: id)
        run("The user replied: \(text)")
    }

    func stop() {
        job?.cancel()
        brain.cancel()
        finish(.stopped, "Stopped")
    }

    func clearMarks() { overlay.clear() }

    private func run(_ prompt: String) {
        job?.cancel()
        job = Task { [weak self] in await self?.loop(prompt) }
    }

    private func finish(_ phase: Phase, _ status: String) {
        self.phase = phase
        self.status = status
        cursor.hide()
    }

    // MARK: Loop

    private func loop(_ firstPrompt: String) async {
        var prompt = firstPrompt
        var failures = 0
        do {
            for step in 0..<Config.maxActSteps {
                try Task.checkCancellation()
                phase = step == 0 ? .thinking : .working
                if step == 0 { status = "Thinking" }

                let window = currentWindow()
                let shot: Shot
                if let window, !Windows.isFrontmost(window) {
                    shot = try await ScreenGrabber.capture(window: window.id)
                } else {
                    shot = try await ScreenGrabber.capture(displayAt: window.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) })
                }
                let items = pid.map { AXSnapshot.collect(pid: $0, within: shot.bounds, window: window?.frame, windowID: window?.id) } ?? []
                let situation = Situation(agent: id, appName: window?.app ?? appName, windowTitle: window?.title ?? "",
                                          windowID: window?.id, background: !(window.map(Windows.isFrontmost) ?? true),
                                          otherAgents: others?() ?? [])
                let reply = try await brain.ask(question: prompt, shot: shot, elements: items, situation: situation)
                try Task.checkCancellation()
                NSLog("Hands #%d step %d: %@ actions=%d done=%@", id, step, reply.say, reply.actions?.count ?? 0, String(describing: reply.done))

                let ctx = ActionContext(pid: pid ?? 0, windowID: window?.id, shot: shot, items: items)
                let marks = Agent.resolve(reply, ctx: ctx)

                if let q = reply.confirm, !q.isEmpty {
                    History.shared.add(.hands, q, agent: id)
                    phase = .waiting
                    status = q
                    cursor.hide()
                    show(marks)
                    onReport?(self, q, marks, .question)
                    return
                }
                let actions = Config.allowActions ? (reply.actions ?? []) : []
                if actions.isEmpty {
                    History.shared.add(.hands, reply.say, agent: id)
                    finish(.done, reply.say)
                    show(marks)
                    onReport?(self, reply.say, marks, .answer)
                    return
                }

                phase = .working
                status = reply.say
                cursor.say(reply.say)
                var notes: [String] = []
                var current = ctx
                var failed = false
                for action in actions {
                    try Task.checkCancellation()
                    do {
                        notes.append(try await perform(action, ctx: current))
                    } catch let e as HandsError {
                        // Tell the model what went wrong and let it look again, rather than giving up.
                        notes.append("couldn't \(action.type): \(e.localizedDescription)")
                        failed = true
                        break
                    }
                    // After switching apps or windows, later actions go to the new one.
                    if action.type == "open_app" || action.type == "use_window" || pid != current.pid {
                        current = ActionContext(pid: pid ?? 0, windowID: windowID, shot: ctx.shot, items: [])
                    }
                    try await Task.sleep(nanoseconds: 300_000_000)
                }
                History.shared.add(.did, notes.joined(separator: ", "), agent: id)
                if failed {
                    failures += 1
                    if failures >= 3 { throw HandsError.message("I kept running into problems, so I stopped. \(notes.last ?? "")") }
                    prompt = "\(notes.joined(separator: "; ")). Look at the screen again and try another way, or set done if you can't."
                    continue
                }
                failures = 0
                if reply.done == true {
                    History.shared.add(.hands, reply.say, agent: id)
                    finish(.done, reply.say)
                    onReport?(self, reply.say, [], .finished)
                    return
                }
                try await Task.sleep(nanoseconds: 600_000_000)
                prompt = "Done: \(notes.joined(separator: "; ")). Here is your window now. Continue the task, or set done if it's finished."
            }
            let msg = "I've stopped after \(Config.maxActSteps) rounds. Ask me to keep going if you want."
            History.shared.add(.hands, msg, agent: id)
            finish(.done, msg)
            onReport?(self, msg, [], .finished)
        } catch is CancellationError {
            // stop() already updated the state.
        } catch {
            guard phase != .stopped else { return }
            NSLog("Hands #%d error: %@", id, error.localizedDescription)
            History.shared.add(.hands, error.localizedDescription, agent: id)
            finish(.failed, error.localizedDescription)
            onReport?(self, error.localizedDescription, [], .failed)
        }
    }

    private var appName: String {
        pid.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } ?? "unknown app"
    }

    /// The agent's window, or the app's front window when that one has closed.
    private func currentWindow() -> WindowInfo? {
        if let windowID, let w = Windows.find(windowID) { return w }
        guard let pid, let w = Windows.front(of: pid) else { return nil }
        windowID = w.id
        return w
    }

    private func perform(_ action: Action, ctx: ActionContext) async throws -> String {
        switch action.type {
        case "open_app":
            let name = action.text ?? ""
            let app = try await ActionRunner.openApp(named: name)
            pid = app.processIdentifier
            windowID = nil
            for _ in 0..<20 where Windows.front(of: app.processIdentifier) == nil {
                try await Task.sleep(nanoseconds: 150_000_000)
            }
            return "opened \(name)"
        case "use_window":
            guard let id = action.window, let w = Windows.find(CGWindowID(id)) else {
                throw HandsError.message("I couldn't find that window.")
            }
            pid = w.pid
            windowID = w.id
            return w.title.isEmpty ? "switched to \(w.app)" : "switched to \(w.app) \"\(w.title)\""
        default:
            if let t = ActionRunner.target(of: action, in: ctx), Windows.find(ctx.windowID ?? 0)?.onScreen ?? true {
                cursor.move(to: t)
                try await Task.sleep(nanoseconds: 380_000_000)
                cursor.tap()
            }
            let note = try await ActionRunner.perform(action, in: ctx)
            // Commands that make a new window: follow it.
            let lower = ((action.text ?? "") + (action.keys ?? "")).lowercased()
            if (action.type == "menu" && lower.contains("new")) || lower == "cmd+n" {
                try await Task.sleep(nanoseconds: 400_000_000)
                windowID = nil
            }
            return note
        }
    }

    private func show(_ marks: [ResolvedMark]) {
        overlay.show(marks)
        DispatchQueue.main.asyncAfter(deadline: .now() + Config.marksLinger) { [weak self] in self?.overlay.clear() }
    }

    // MARK: Marks

    static func resolve(_ reply: Reply, ctx: ActionContext) -> [ResolvedMark] {
        let shot = ctx.shot
        var out: [ResolvedMark] = []
        for m in reply.marks ?? [] {
            let kind: ResolvedMark.Kind
            switch m.kind {
            case "note": out.append(ResolvedMark(kind: .note, rect: .zero, label: m.label)); continue
            case "box": kind = .box
            case "circle": kind = .circle
            case "underline": kind = .underline
            case "arrow": kind = .arrow
            default: kind = .ring
            }
            var rect: CGRect?
            if let id = m.element, let item = ctx.items.first(where: { $0.id == id }) {
                rect = item.frame
            } else if let x = m.x, let y = m.y {
                if let w = m.w, let h = m.h, w > 4, h > 4 {
                    rect = shot.rectToGlobal(CGRect(x: x, y: y, width: w, height: h))
                } else {
                    rect = CGRect(origin: shot.toGlobal(CGPoint(x: x, y: y)), size: .zero)
                }
            }
            guard var r = rect else { continue }
            switch kind {
            case .ring:
                r = CGRect(origin: CGPoint(x: r.midX, y: r.midY), size: .zero)
                out.append(ResolvedMark(kind: .ring, rect: r, label: m.label))
            case .arrow:
                if let x2 = m.x2, let y2 = m.y2 {
                    // An arrow from a spot to the target; with an element, it points at the element.
                    let end = m.element != nil ? CGPoint(x: r.midX, y: r.midY) : shot.toGlobal(CGPoint(x: x2, y: y2))
                    let start = m.element != nil ? shot.toGlobal(CGPoint(x: x2, y: y2)) : r.origin
                    out.append(ResolvedMark(kind: .arrow, rect: CGRect(origin: start, size: .zero), end: end, label: m.label))
                } else {
                    let end = CGPoint(x: r.midX, y: r.midY)
                    out.append(ResolvedMark(kind: .arrow, rect: CGRect(origin: CGPoint(x: end.x - 90, y: end.y + 70), size: .zero), end: end, label: m.label))
                }
            default:
                if r.width < 4 || r.height < 4 { r = r.insetBy(dx: -20, dy: -14) }
                out.append(ResolvedMark(kind: kind, rect: r, label: m.label))
            }
        }
        return out
    }
}

// MARK: - Agent pointer

/// An agent's own pointer on screen, in its colour, with a small glass caption saying
/// what it's doing. It's drawn on top of everything and never moves the real mouse.
@MainActor
final class AgentCursor {
    private let panel: NSPanel
    private let caption = NSTextField(labelWithString: "")
    private let pill: NSView
    private let arrow: CAShapeLayer
    private var timer: Timer?
    private var position: CGPoint?      // Cocoa global (bottom-left origin)
    private var goal: CGPoint = .zero
    private let size = CGSize(width: 300, height: 90)

    init(color: NSColor) {
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        arrow = PointerShape.layer(color: color)
        arrow.frame = CGRect(x: 0, y: size.height - 34, width: 26, height: 34)
        root.layer?.addSublayer(arrow)

        caption.font = .systemFont(ofSize: 12, weight: .medium)
        caption.textColor = .labelColor
        caption.lineBreakMode = .byTruncatingTail
        caption.maximumNumberOfLines = 1
        if #available(macOS 26.0, *) {
            let g = NSGlassEffectView()
            g.cornerRadius = 12
            g.tintColor = color.withAlphaComponent(0.25)
            let inner = NSView()
            inner.addSubview(caption)
            g.contentView = inner
            pill = g
        } else {
            let v = NSVisualEffectView()
            v.material = .popover
            v.state = .active
            v.wantsLayer = true
            v.layer?.cornerRadius = 12
            v.addSubview(caption)
            pill = v
        }
        root.addSubview(pill)
        panel.contentView = root
    }

    func say(_ text: String) {
        caption.stringValue = text
        caption.sizeToFit()
        let w = min(240, caption.frame.width + 4)
        caption.frame = NSRect(x: 10, y: 5, width: w, height: 16)
        pill.frame = NSRect(x: 20, y: size.height - 32 - 26, width: w + 20, height: 26)
        pill.isHidden = text.isEmpty
    }

    /// Glides to a point (global CoreGraphics coordinates, top-left origin).
    func move(to cgPoint: CGPoint) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        goal = CGPoint(x: cgPoint.x, y: primaryHeight - cgPoint.y)
        if position == nil {
            let m = NSEvent.mouseLocation
            position = CGPoint(x: m.x + 40, y: m.y - 40)
            place()
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.2; panel.animator().alphaValue = 1 }
        }
        if timer == nil {
            let t = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.step() } }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    /// A small press animation at the current spot.
    func tap() {
        let squeeze = CABasicAnimation(keyPath: "transform.scale")
        squeeze.fromValue = 1
        squeeze.toValue = 0.8
        squeeze.duration = 0.09
        squeeze.autoreverses = true
        arrow.add(squeeze, forKey: "tap")
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        guard position != nil else { return }
        position = nil
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; panel.animator().alphaValue = 0 },
                                             completionHandler: { [panel] in MainActor.assumeIsolated { panel.orderOut(nil) } })
    }

    private func step() {
        guard var p = position else { return }
        let dx = goal.x - p.x, dy = goal.y - p.y
        guard abs(dx) > 0.3 || abs(dy) > 0.3 else { return }
        p.x += dx * 0.18
        p.y += dy * 0.18
        position = p
        place()
    }

    private func place() {
        guard let p = position else { return }
        panel.setFrameOrigin(CGPoint(x: p.x - 2, y: p.y - size.height + 2))
    }
}

/// The pointer arrow used by Hands and its agents.
enum PointerShape {
    /// The Hands pointer: a geometric arrow with a straight left edge and a notched tail,
    /// drawn with softly rounded corners. Points are in a top-left-origin 26x32 box.
    static let outline: [CGPoint] = [(2, 2), (24.7, 21.3), (17.1, 25.2), (10.3, 19.6), (10.3, 28.4), (2, 32)]
        .map { CGPoint(x: $0.0, y: $0.1) }

    /// The outline as a path with rounded corners. `flipped` false gives bottom-left-origin layer coordinates.
    static func path(flipped: Bool, height: CGFloat = 34, radius: CGFloat = 1.6) -> CGPath {
        let pts = outline.map { flipped ? $0 : CGPoint(x: $0.x, y: height - $0.y) }
        let path = CGMutablePath()
        let n = pts.count
        let mid = { (a: CGPoint, b: CGPoint) in CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
        path.move(to: mid(pts[n - 1], pts[0]))
        for i in 0..<n {
            path.addArc(tangent1End: pts[i], tangent2End: pts[(i + 1) % n], radius: i == 0 ? radius * 0.6 : radius)
        }
        path.closeSubpath()
        return path
    }

    /// Styled like the system pointer: solid fill, crisp white outline, soft shadow.
    static func style(_ shape: CAShapeLayer, color: NSColor, shadowDown: CGFloat) {
        shape.fillColor = color.cgColor
        shape.strokeColor = NSColor.white.cgColor
        shape.lineWidth = 1.6
        shape.lineJoin = .round
        shape.shadowColor = NSColor.black.cgColor
        shape.shadowOpacity = 0.35
        shape.shadowRadius = 2.5
        shape.shadowOffset = CGSize(width: 0, height: shadowDown)
    }

    static func layer(color: NSColor) -> CAShapeLayer {
        let shape = CAShapeLayer()
        shape.path = path(flipped: false)
        style(shape, color: color, shadowDown: -1.2)
        shape.anchorPoint = CGPoint(x: 0.08, y: 0.94)
        return shape
    }
}
