import AppKit
import Combine
import QuartzCore
import SwiftUI

/// While agents work: a small glass pill at the top of the screen listing them, each in its colour
/// with a stop button, and a soft glow along the screen edges in the newest agent's colour, so it's
/// always clear that something is acting on the Mac. Both go away when the last agent finishes.
@MainActor
final class AgentPill {
    private let model = PillModel()
    private let panel: NSPanel
    private let host: NSHostingView<PillView>
    private var glows: [EdgeGlow] = []
    /// Whether the pill should be on screen now. A fade-out that finishes after a newer update
    /// checks this, so it can't hide a pill that is wanted again.
    private var wanted = false
    /// The agent the glow is coloured for; the glow breathes again when this changes.
    private var glowAgent: ObjectIdentifier?
    var onStop: ((Agent) -> Void)?

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 40),
                        styleMask: [.nonactivatingPanel, .borderless],
                        backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        host = NSHostingView(rootView: PillView(model: model, stop: { _ in }))
        host.rootView = PillView(model: model, stop: { [weak self] agent in self?.onStop?(agent) })
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = 20
            glass.contentView = host
            panel.contentView = glass
        } else {
            let blur = NSVisualEffectView()
            blur.material = .hudWindow
            blur.state = .active
            blur.wantsLayer = true
            blur.layer?.cornerRadius = 20
            blur.layer?.masksToBounds = true
            host.frame = blur.bounds
            host.autoresizingMask = [.width, .height]
            blur.addSubview(host)
            panel.contentView = blur
        }
    }

    /// Shows the agents that are running (or hides everything when none are).
    func update(_ agents: [Agent]) {
        guard !agents.isEmpty else {
            glows.forEach { $0.hide() }
            glowAgent = nil
            guard wanted else { return }
            wanted = false
            // Fade out with the last agents still drawn (an emptied pill would fade as a blank
            // capsule), and take no clicks meanwhile: their stop buttons no longer mean anything.
            panel.ignoresMouseEvents = true
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.wanted else { return }
                    self.panel.orderOut(nil)
                    self.model.agents = []
                }
            })
            return
        }
        model.agents = agents
        // Size to the content, centred under the menu bar of the screen with the mouse.
        let size = host.fittingSize
        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
        if let f = screen?.visibleFrame {
            let w = max(160, size.width), h = max(36, size.height)
            let frame = NSRect(x: f.midX - w / 2, y: f.maxY - h - 8, width: w, height: h)
            if panel.isVisible, frame != panel.frame {
                // Grow and shrink smoothly as the agent's words change, rather than jumping.
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.22
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().setFrame(frame, display: true)
                }
            } else {
                panel.setFrame(frame, display: true)
            }
        }
        if !wanted {
            // Fade in; if a fade-out was still running this picks up from wherever it had got to.
            wanted = true
            panel.ignoresMouseEvents = false
            if !panel.isVisible { panel.alphaValue = 0 }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        }
        if !Config.noOverlay { panel.orderFrontRegardless() }
        // The glow wears the colour of the newest agent that is working.
        let lead = agents.last(where: { $0.phase == .working || $0.phase == .thinking }) ?? agents.last
        let color = lead?.color ?? .controlAccentColor
        let leadID = lead.map { ObjectIdentifier($0) }
        let changed = leadID != glowAgent
        glowAgent = leadID
        if glows.count != NSScreen.screens.count {
            glows.forEach { $0.hide() }
            glows = NSScreen.screens.map { EdgeGlow(screen: $0) }
        }
        glows.forEach { $0.show(color, breathe: changed) }
    }
}

private final class PillModel: ObservableObject {
    @Published var agents: [Agent] = []
}

private struct PillView: View {
    @ObservedObject var model: PillModel
    let stop: (Agent) -> Void

    var body: some View {
        HStack(spacing: 6) {
            ForEach(model.agents) { PillChip(agent: $0, stop: stop) }
            if model.agents.count > 1 {
                Text("esc esc stops all")
                    .font(.system(size: 10, weight: .medium))
                    .monospaced()
                    .foregroundStyle(.tertiary)
                    .padding(.trailing, 6)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .fixedSize()
    }
}

private struct PillChip: View {
    @ObservedObject var agent: Agent
    let stop: (Agent) -> Void
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 8) {
            // A live dot: it breathes while the agent thinks or works, and holds still when it waits.
            ZStack {
                Circle()
                    .stroke(Color(nsColor: agent.color).opacity(busy ? 0.5 : 0), lineWidth: 1.5)
                    .frame(width: 14, height: 14)
                    .scaleEffect(pulse && busy ? 1.15 : 0.6)
                    .opacity(pulse && busy ? 0 : 1)
                Circle()
                    .fill(Color(nsColor: agent.color))
                    .frame(width: 7, height: 7)
            }
            .frame(width: 14, height: 14)
            .onAppear { withAnimation(.easeOut(duration: 1.1).repeatForever(autoreverses: false)) { pulse = true } }
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 260, alignment: .leading)
                .contentTransition(.opacity)
                .animation(.easeOut(duration: 0.18), value: label)
            Button { stop(agent) } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(.quaternary))
            }
            .buttonStyle(.plain)
            .help("Stop this agent")
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color(nsColor: agent.color).opacity(agent.countingDown ? 0.28 : 0.08)))
    }

    private var busy: Bool { agent.phase == .thinking || agent.phase == .working }

    /// What the agent is doing right now, in its own words; the task until it has said anything.
    private var label: String {
        if agent.countingDown || agent.phase == .waiting { return agent.status }
        let s = agent.status.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty || s == "Thinking" ? agent.task : s
    }
}

/// A soft glow along the edges of one screen. It breathes twice when it appears or a different
/// agent takes over, then holds steady: a full-screen layer animating forever keeps the GPU busy
/// for as long as an agent runs. Click-through and never in screenshots Hands takes (its own
/// windows are left out of captures).
@MainActor
private final class EdgeGlow {
    private let window: NSWindow
    private let edges: [CAGradientLayer]
    private let screen: NSScreen

    init(screen: NSScreen) {
        self.screen = screen
        window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        let root = CALayer()
        window.contentView?.wantsLayer = true
        window.contentView?.layer = root
        edges = (0..<4).map { _ in CAGradientLayer() }
        edges.forEach(root.addSublayer)
    }

    func show(_ color: NSColor, breathe: Bool = true) {
        let b = CGRect(origin: .zero, size: screen.frame.size)
        let depth: CGFloat = 22
        let strong = color.withAlphaComponent(0.55).cgColor, clear = color.withAlphaComponent(0).cgColor
        // top, bottom, left, right: each fades from the edge inward
        let frames = [CGRect(x: 0, y: b.height - depth, width: b.width, height: depth),
                      CGRect(x: 0, y: 0, width: b.width, height: depth),
                      CGRect(x: 0, y: 0, width: depth, height: b.height),
                      CGRect(x: b.width - depth, y: 0, width: depth, height: b.height)]
        let starts = [CGPoint(x: 0.5, y: 1), CGPoint(x: 0.5, y: 0), CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5)]
        let ends = [CGPoint(x: 0.5, y: 0), CGPoint(x: 0.5, y: 1), CGPoint(x: 1, y: 0.5), CGPoint(x: 0, y: 0.5)]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, e) in edges.enumerated() {
            e.frame = frames[i]
            e.colors = [strong, clear]
            e.startPoint = starts[i]
            e.endPoint = ends[i]
        }
        CATransaction.commit()
        window.setFrame(screen.frame, display: false)
        if !window.isVisible {
            window.alphaValue = 0
            if !Config.noOverlay { window.orderFrontRegardless() }
            NSAnimationContext.runAnimationGroup { $0.duration = 0.4; window.animator().alphaValue = 1 }
            startBreathing()
        } else {
            NSAnimationContext.runAnimationGroup { $0.duration = 0.2; window.animator().alphaValue = 1 }
            if breathe { startBreathing() }
        }
    }

    /// Two slow breaths, then the glow rests at full strength (the animation removes itself).
    /// Skipped with Reduce Motion on: the glow just fades in and stays.
    private func startBreathing() {
        guard let layer = window.contentView?.layer else { return }
        layer.removeAnimation(forKey: "breathe")
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let breathe = CABasicAnimation(keyPath: "opacity")
        breathe.fromValue = 1
        breathe.toValue = 0.45
        breathe.duration = 1.6
        breathe.autoreverses = true
        breathe.repeatCount = 2
        breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(breathe, forKey: "breathe")
    }

    func hide() {
        guard window.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.35; window.animator().alphaValue = 0 },
                                             completionHandler: { [weak window] in if window?.alphaValue == 0 { window?.orderOut(nil) } })
    }
}
