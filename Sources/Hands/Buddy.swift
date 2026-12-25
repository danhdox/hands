import AppKit
import QuartzCore

private let buddyAccent = NSColor.controlAccentColor

/// The on-screen companion: a small pointer that trails your mouse with a
/// Liquid Glass bubble beside it. It appears only while Hands is listening,
/// thinking or working, and flies to whatever it is pointing at or clicking.
@MainActor
final class Buddy {
    private let pointerPanel: NSPanel
    private let bubblePanel: NSPanel
    private let bubble = BubbleView()
    private var followTimer: Timer?
    private var hideWork: DispatchWorkItem?

    /// Current pointer tip position, Cocoa global coordinates (bottom-left origin).
    private var tipPosition: CGPoint = .zero
    /// When set, the buddy flies here and stays instead of trailing the mouse.
    private var pinnedTarget: CGPoint?
    private var isShowing = false
    /// The bubble panel's current size, eased toward the bubble's wanted size so text changes don't jump.
    private var bubbleSize: CGSize = .zero
    /// When the last motion step ran, so easing follows the clock rather than the frame rate.
    private var lastStep: CFTimeInterval = 0

    private let pointerSize = CGSize(width: 28, height: 36)
    /// Where the buddy sits relative to the real mouse: just below-right, so it never covers it.
    private let trailOffset = CGPoint(x: 16, y: -18)

    init() {
        pointerPanel = Buddy.makeClickThroughPanel(size: pointerSize)
        pointerPanel.contentView = BuddyPointerView(frame: NSRect(origin: .zero, size: pointerSize))
        bubblePanel = Buddy.makeClickThroughPanel(size: CGSize(width: 200, height: 48))
        bubblePanel.contentView = bubble
    }

    // MARK: Public

    func show(_ status: String, _ body: String = "", autoHideAfter: TimeInterval? = nil) {
        hideWork?.cancel()
        bubble.update(state: BubbleView.State(status), text: body)
        if !isShowing {
            isShowing = true
            tipPosition = mouseTrailPoint()
            bubbleSize = bubble.fittingSize
            layoutBubble()
            pointerPanel.alphaValue = 0
            bubblePanel.alphaValue = 0
            if !Config.noOverlay { pointerPanel.orderFrontRegardless() }
            if !Config.noOverlay { bubblePanel.orderFrontRegardless() }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                pointerPanel.animator().alphaValue = 1
                bubblePanel.animator().alphaValue = 1
            }
            startFollowing()
        }
        if let delay = autoHideAfter {
            let work = DispatchWorkItem { [weak self] in self?.hide() }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    /// Flies the buddy to a point (global CoreGraphics coordinates, top-left origin) and keeps it there.
    func point(at globalTopLeftPoint: CGPoint) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        pinnedTarget = CGPoint(x: globalTopLeftPoint.x, y: primaryHeight - globalTopLeftPoint.y)
    }

    /// Live microphone level for the waveform, 0...1.
    func setLevel(_ level: Float) { bubble.setLevel(level) }

    func hide() {
        hideWork?.cancel()
        pinnedTarget = nil
        guard isShowing else { return }
        isShowing = false
        followTimer?.invalidate()
        followTimer = nil
        bubble.stopAnimating()
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.25
            pointerPanel.animator().alphaValue = 0
            bubblePanel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isShowing else { return }
                self.pointerPanel.orderOut(nil)
                self.bubblePanel.orderOut(nil)
            }
        })
    }

    // MARK: Motion

    private func mouseTrailPoint() -> CGPoint {
        let mouse = NSEvent.mouseLocation
        return CGPoint(x: mouse.x + trailOffset.x, y: mouse.y + trailOffset.y)
    }

    private func startFollowing() {
        followTimer?.invalidate()
        lastStep = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.step() }
        }
        RunLoop.main.add(timer, forMode: .common)
        followTimer = timer
    }

    /// Eases the tip toward its goal every frame: snappy when trailing the mouse,
    /// a slower glide when flying to a target.
    /// The share of the gap closed depends on the time since the last step, so the motion keeps
    /// the same speed when the timer runs late or frames drop. The rates are the old per-frame
    /// factors (0.35, 0.16, and 0.3 for the bubble) at 60 Hz: rate = -ln(1 - factor) * 60.
    private func step() {
        let now = CACurrentMediaTime()
        // Capped so a long stall eases back in instead of jumping.
        let dt = min(0.1, max(0, now - lastStep))
        lastStep = now
        let goal = pinnedTarget ?? mouseTrailPoint()
        let easing = CGFloat(1 - exp(-dt * (pinnedTarget == nil ? 25.85 : 10.46)))
        let sizeEasing = CGFloat(1 - exp(-dt * 21.4))
        let dx = goal.x - tipPosition.x
        let dy = goal.y - tipPosition.y
        let want = bubble.fittingSize
        let dw = want.width - bubbleSize.width
        let dh = want.height - bubbleSize.height
        guard abs(dx) > 0.3 || abs(dy) > 0.3 || abs(dw) > 0.3 || abs(dh) > 0.3 else { return }
        tipPosition.x += dx * easing
        tipPosition.y += dy * easing
        bubbleSize.width = abs(dw) > 0.3 ? bubbleSize.width + dw * sizeEasing : want.width
        bubbleSize.height = abs(dh) > 0.3 ? bubbleSize.height + dh * sizeEasing : want.height
        pointerPanel.setFrameOrigin(CGPoint(x: tipPosition.x - 2, y: tipPosition.y - pointerSize.height + 2))
        layoutBubble()
    }

    /// Puts the bubble beside the pointer, flipping left or above when it would run off screen.
    /// The panel is larger than the glass by `BubbleView.margin` on every side, so the
    /// glass edge and shadow render fully instead of being clipped into dark corners.
    private func layoutBubble() {
        let m = BubbleView.margin
        let size = CGSize(width: bubbleSize.width - 2 * m, height: bubbleSize.height - 2 * m)
        let screen = NSScreen.screens.first { $0.frame.contains(tipPosition) } ?? NSScreen.main ?? NSScreen.screens[0]
        let visible = screen.visibleFrame

        var origin = CGPoint(x: tipPosition.x + 32, y: tipPosition.y - size.height - 6)
        if origin.x + size.width > visible.maxX - 8 { origin.x = tipPosition.x - size.width - 10 }
        if origin.y < visible.minY + 8 { origin.y = tipPosition.y + 16 }
        origin.x = min(max(visible.minX + 8, origin.x), visible.maxX - size.width - 8)
        origin.y = min(max(visible.minY + 8, origin.y), visible.maxY - size.height - 8)
        // Keep the glass's top-left corner fixed while it grows, like a message bubble.
        bubblePanel.setFrame(NSRect(x: origin.x - m, y: origin.y - m, width: bubbleSize.width, height: bubbleSize.height), display: true)
    }

    private static func makeClickThroughPanel(size: CGSize) -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        return panel
    }
}

// MARK: - Bubble

/// A glass bubble in the style of the system: sentence-case status with an
/// SF Symbol (a live waveform while listening), and message text that sizes the bubble.
@MainActor
private final class BubbleView: NSView {
    enum State: Equatable {
        case listening, thinking, working, message(String)
        init(_ status: String) {
            switch status.lowercased() {
            case "listening": self = .listening
            case "thinking": self = .thinking
            case "working": self = .working
            default: self = .message(status)
            }
        }
    }

    /// Transparent room around the glass inside the panel.
    static let margin: CGFloat = 24
    private static let insets = NSEdgeInsets(top: 11, left: 16, bottom: 13, right: 16)
    private let maxTextWidth: CGFloat = 280
    private var state: State?
    private var textWidth: NSLayoutConstraint!
    private var contentSize: CGSize = CGSize(width: 120, height: 36)
    private let icon = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let wave = WaveformView()
    private let textLabel = NSTextField(wrappingLabelWithString: "")
    private let stack = NSStackView()
    private var glass: NSView!

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        icon.contentTintColor = buddyAccent
        statusLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        statusLabel.textColor = .secondaryLabelColor
        let header = NSStackView(views: [wave, icon, statusLabel])
        header.orientation = .horizontal
        header.spacing = 5
        header.alignment = .centerY

        textLabel.font = .systemFont(ofSize: 15, weight: .regular)
        textLabel.textColor = .labelColor
        textLabel.maximumNumberOfLines = 10
        textLabel.lineBreakMode = .byWordWrapping
        textLabel.translatesAutoresizingMaskIntoConstraints = false
        textWidth = textLabel.widthAnchor.constraint(equalToConstant: maxTextWidth)
        textWidth.isActive = true

        stack.setViews([header, textLabel], in: .top)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = BubbleView.insets
        stack.translatesAutoresizingMaskIntoConstraints = false

        if #available(macOS 26.0, *) {
            // Liquid Glass: refracts what's behind it, adapts to light and dark.
            let g = NSGlassEffectView()
            g.cornerRadius = 20
            g.style = .clear
            let inner = NSView()
            inner.translatesAutoresizingMaskIntoConstraints = false
            inner.addSubview(stack)
            g.contentView = inner
            pinTopLeading(stack, to: inner)
            glass = g
        } else {
            let blur = NSVisualEffectView()
            blur.material = .popover
            blur.blendingMode = .behindWindow
            blur.state = .active
            blur.wantsLayer = true
            blur.layer?.cornerRadius = 20
            blur.layer?.cornerCurve = .continuous
            blur.layer?.masksToBounds = true
            blur.addSubview(stack)
            pinTopLeading(stack, to: blur)
            glass = blur
        }
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        let m = BubbleView.margin
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor, constant: m),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -m),
            glass.topAnchor.constraint(equalTo: topAnchor, constant: m),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -m),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Panel size wanted for the current content: glass plus the clear margin.
    override var fittingSize: NSSize {
        CGSize(width: contentSize.width + 2 * BubbleView.margin, height: contentSize.height + 2 * BubbleView.margin)
    }

    /// Measures the text itself so the bubble is exactly as wide as the longest line,
    /// with the same padding on the right as on the left.
    private func measure() {
        var width: CGFloat = 0
        if !textLabel.isHidden {
            let bounds = (textLabel.stringValue as NSString).boundingRect(
                with: CGSize(width: maxTextWidth, height: 10_000),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: textLabel.font!])
            width = min(maxTextWidth, ceil(bounds.width) + 6)   // + the text field's own inset
            textWidth.constant = width
        }
        stack.layoutSubtreeIfNeeded()
        let header = stack.views[0].fittingSize.width
        let fit = stack.fittingSize
        contentSize = CGSize(width: ceil(max(width, header) + BubbleView.insets.left + BubbleView.insets.right),
                             height: ceil(fit.height))
    }

    func update(state: State, text: String) {
        if state != self.state { setState(state) }
        textLabel.stringValue = text
        textLabel.isHidden = text.isEmpty
        measure()
    }

    /// Changes the header only when the state changes, so live text updates don't restart its animation.
    private func setState(_ state: State) {
        self.state = state
        let symbol: String
        let title: String
        switch state {
        case .listening: symbol = "waveform"; title = "Listening"
        case .thinking: symbol = "sparkle"; title = "Thinking"
        case .working: symbol = "cursorarrow.click.2"; title = "Working on it"
        case .message(let t): symbol = "sparkle"; title = t
        }
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        statusLabel.stringValue = title
        // While listening, a waveform that follows the user's voice stands in for the icon.
        wave.isHidden = state != .listening
        icon.isHidden = state == .listening
        if state != .listening { wave.reset() }
    }

    func setLevel(_ level: Float) { wave.push(level) }

    func stopAnimating() {
        state = nil
        wave.reset()
    }

    private func pinTopLeading(_ view: NSView, to container: NSView) {
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
        ])
    }
}

/// Bars that rise and fall with the microphone level, newest on the right.
@MainActor
private final class WaveformView: NSView {
    private let count = 7
    private var bars: [CALayer] = []
    private var levels: [CGFloat]
    private let barWidth: CGFloat = 2.5, gap: CGFloat = 2, height: CGFloat = 16

    override init(frame: NSRect) {
        levels = Array(repeating: 0, count: count)
        super.init(frame: .zero)
        wantsLayer = true
        for i in 0..<count {
            let bar = CALayer()
            bar.backgroundColor = buddyAccent.cgColor
            bar.cornerRadius = barWidth / 2
            bar.frame = CGRect(x: CGFloat(i) * (barWidth + gap), y: (height - barWidth) / 2, width: barWidth, height: barWidth)
            layer?.addSublayer(bar)
            bars.append(bar)
        }
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: CGFloat(count) * (barWidth + gap) - gap).isActive = true
        heightAnchor.constraint(equalToConstant: height).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Adds a new reading; the shape is shaped like a voice meter: louder in the middle bars.
    func push(_ level: Float) {
        let l = CGFloat(level)
        levels.removeFirst()
        levels.append(l)
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.08)
        for (i, bar) in bars.enumerated() {
            let center = 1 - abs(CGFloat(i) - CGFloat(count - 1) / 2) / CGFloat(count) * 0.9
            let v = max(levels[i], l * 0.6) * center
            let h = max(barWidth, min(height, barWidth + v * (height - barWidth) * 1.3))
            bar.frame = CGRect(x: bar.frame.minX, y: (height - h) / 2, width: barWidth, height: h)
        }
        CATransaction.commit()
    }

    func reset() {
        levels = Array(repeating: 0, count: count)
        for bar in bars { bar.frame = CGRect(x: bar.frame.minX, y: (height - barWidth) / 2, width: barWidth, height: barWidth) }
    }
}

/// The buddy's pointer: an accent-coloured arrow with a white outline and soft glow.
private final class BuddyPointerView: NSView {
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let shape = CAShapeLayer()
        shape.path = PointerShape.path(flipped: true)
        PointerShape.style(shape, color: buddyAccent, shadowDown: 1.2)
        layer?.addSublayer(shape)
    }

    required init?(coder: NSCoder) { fatalError() }
}
