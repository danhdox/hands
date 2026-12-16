import AppKit
import Combine
import SwiftUI

/// The running agents, for the panel and menu.
@MainActor
final class AgentStore: ObservableObject {
    @Published var agents: [Agent] = []
    var active: [Agent] { agents.filter(\.isActive) }
}

/// A floating glass panel, like Spotlight: type a task, see what every agent is doing,
/// and scroll the shared history. It takes typing without pulling the user out of their app.
@MainActor
final class HandsPanel {
    private let panel: KeyPanel
    var onSubmit: ((String, Agent?) -> Void)?
    var onStop: ((Agent) -> Void)?
    var isVisible: Bool { panel.isVisible }

    init(store: AgentStore) {
        panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 520),
                         styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView, .resizable],
                         backing: .buffered, defer: true)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.minSize = NSSize(width: 360, height: 300)

        let view = PanelView(store: store, history: History.shared,
                             submit: { [weak self] text, agent in self?.onSubmit?(text, agent) },
                             stop: { [weak self] agent in self?.onStop?(agent) },
                             close: { [weak self] in self?.hide() })
        let host = NSHostingView(rootView: view)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = 22
            glass.contentView = host
            panel.contentView = glass
        } else {
            let blur = NSVisualEffectView()
            blur.material = .popover
            blur.state = .active
            blur.wantsLayer = true
            blur.layer?.cornerRadius = 22
            host.frame = blur.bounds
            host.autoresizingMask = [.width, .height]
            blur.addSubview(host)
            panel.contentView = blur
        }
        panel.onEscape = { [weak self] in self?.hide() }
    }

    func toggle() { isVisible ? hide() : show() }

    func show() {
        if !panel.isVisible, let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            let f = screen.visibleFrame
            panel.setFrameOrigin(CGPoint(x: f.midX - panel.frame.width / 2, y: f.maxY - panel.frame.height - 90))
        }
        panel.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: .handsPanelFocus, object: nil)
    }

    func hide() { panel.orderOut(nil) }
}

extension Notification.Name {
    static let handsPanelFocus = Notification.Name("HandsPanelFocus")
}

/// A panel that takes keyboard input without activating Hands.
private final class KeyPanel: NSPanel {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

// MARK: - SwiftUI

private struct PanelView: View {
    @ObservedObject var store: AgentStore
    @ObservedObject var history: History
    let submit: (String, Agent?) -> Void
    let stop: (Agent) -> Void
    let close: () -> Void
    @State private var text = ""
    @State private var target: Agent?      // the running agent the next message goes to, if picked
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Hands", systemImage: "sparkle")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Hold ⌘⌥ to talk")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 8)

            let running = store.agents.filter(\.isActive)
            if !running.isEmpty {
                VStack(spacing: 6) {
                    ForEach(running) { agent in
                        AgentRow(agent: agent, stop: stop, picked: target === agent)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                target = target === agent ? nil : agent
                                focused = true
                            }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if history.entries.isEmpty {
                            Text("Ask a question or give Hands a task. Agents work in the background, each with its own pointer, and share this history.")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                                .padding(.top, 30)
                                .frame(maxWidth: .infinity)
                                .multilineTextAlignment(.center)
                        }
                        ForEach(history.entries) { HistoryRow(entry: $0).id($0.id) }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .onAppear { proxy.scrollTo(history.entries.last?.id, anchor: .bottom) }
                .onChange(of: history.entries.count) { _, _ in
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(history.entries.last?.id, anchor: .bottom) }
                }
            }

            HStack(spacing: 8) {
                if let t = target, t.isActive {
                    Button { target = nil } label: {
                        HStack(spacing: 4) {
                            Circle().fill(Color(nsColor: t.color)).frame(width: 7, height: 7)
                            Text("#\(t.id)").font(.system(size: 12, weight: .semibold))
                            Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Capsule().fill(Color(nsColor: t.color).opacity(0.18)))
                    }
                    .buttonStyle(.plain)
                    .help("Talking to this agent. Click to start new tasks instead.")
                }
                TextField(target?.isActive == true ? "Tell it something: \"no, the other one\"" : "Ask Hands, or give it a task (click an agent to talk to it)", text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .focused($focused)
                    .onSubmit(send)
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(text.isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Color.accentColor))
                }
                .buttonStyle(.plain)
                .disabled(text.isEmpty)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.quaternary.opacity(0.5)))
            .padding(12)
        }
        .onReceive(NotificationCenter.default.publisher(for: .handsPanelFocus)) { _ in focused = true }
    }

    private func send() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        text = ""
        submit(t, target?.isActive == true ? target : nil)
    }
}

private struct AgentRow: View {
    @ObservedObject var agent: Agent
    let stop: (Agent) -> Void
    var picked = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(Color(nsColor: agent.color)).frame(width: 9, height: 9).padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(agent.task).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Text(agent.status).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 4)
            Button { stop(agent) } label: {
                Image(systemName: "stop.circle.fill").font(.system(size: 17)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Stop this agent")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.quaternary.opacity(0.45)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(Color(nsColor: agent.color).opacity(picked ? 0.9 : 0), lineWidth: 1.5))
    }
}

private struct HistoryRow: View {
    let entry: HistoryEntry

    var body: some View {
        switch entry.role {
        case .user:
            HStack {
                Spacer(minLength: 60)
                Text(entry.text)
                    .font(.system(size: 14))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 17, style: .continuous).fill(Color.accentColor))
                    .textSelection(.enabled)
            }
        case .hands:
            HStack(alignment: .top, spacing: 6) {
                Circle().fill(color).frame(width: 7, height: 7).padding(.top, 13)
                Text(entry.text)
                    .font(.system(size: 14))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 17, style: .continuous).fill(.quaternary.opacity(0.6)))
                    .textSelection(.enabled)
                Spacer(minLength: 40)
            }
        case .did:
            Label(entry.text, systemImage: "checkmark")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .lineLimit(2)
                .padding(.leading, 13)
        }
    }

    private var color: Color {
        entry.agent > 0 ? Color(nsColor: Agent.palette[(entry.agent - 1) % Agent.palette.count]) : .secondary
    }
}
