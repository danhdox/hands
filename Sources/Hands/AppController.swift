import AppKit
import AVFoundation
import Combine
import Speech

/// The menu-bar app: voice and typed input, and the agents doing the work.
/// Listening never stops running agents; each new request starts another agent,
/// and an answer to an agent's question goes back to that agent.
@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var panelKey: HotKey?                  // ⌃⌥Space opens the panel
    private let modifierHold = ModifierHold()      // hold ⌘⌥ to talk
    private var escKey: HotKey?
    private var listening = false
    private var targetApp: NSRunningApplication?

    private let listener = SpeechListener()
    private let hud = Buddy()                      // pointer + glass bubble beside the mouse
    private let speaker = Speaker()
    private let store = AgentStore()
    private lazy var panel = HandsPanel(store: store)
    private var nextAgentID = (History.shared.entries.map(\.agent).max() ?? 0) + 1
    private var pendingReports: [() -> Void] = []
    private var watchers: [Int: AnyCancellable] = [:]
    private var hudOwner: Int?                     // agent whose words are in the bubble
    private lazy var toolHost = ToolHost(hud: hud, speaker: speaker)   // Claude using Hands as a tool
    private var controlServer: ControlServer?
    private var fileBridge: FileBridge?

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateIcon()
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        panelKey = HotKey(keyCode: KeyCodes.space, modifiers: KeyCodes.controlOption) { [weak self] pressed in
            if pressed { self?.togglePanel() }
        }
        let host = toolHost
        controlServer = ControlServer { request in await host.handle(request) }
        controlServer?.start()
        fileBridge = FileBridge { request in await host.handle(request) }
        fileBridge?.start()
        panel.onSubmit = { [weak self] text in self?.route(text) }
        panel.onStop = { [weak self] agent in self?.stop(agent) }

        modifierHold.onStart = { [weak self] in self?.startListening() }
        modifierHold.onEnd = { [weak self] in self?.finishListening() }
        listener.onPartial = { [weak self] text in
            guard let self, self.listening else { return }
            self.hud.show("Listening", text)
        }
        listener.onLevel = { [weak self] level in
            guard let self, self.listening else { return }
            self.hud.setLevel(level)
        }

        if !AXSnapshot.trusted {
            AXSnapshot.promptForTrust()
            hud.show("Hands", "Turn on Accessibility for Hands so it can work in your apps. Then quit and reopen Hands.", autoHideAfter: 10)
        }
        devHooks()
        // A one-time welcome, never again on later launches (Claude Code starts Hands in the background often).
        if !UserDefaults.standard.bool(forKey: "welcomed"), CommandLine.arguments.count == 1 {
            UserDefaults.standard.set(true, forKey: "welcomed")
            hud.show("Hands is ready", "Hold ⌘⌥ and ask, or press ⌃⌥Space to type.", autoHideAfter: 6)
        }
    }

    /// `--bubble "text"` streams text into the bubble; `--do "task"` runs a task as if spoken.
    private func devHooks() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--bubble"), i + 1 < args.count {
            let words = args[i + 1].split(separator: " ")
            for n in 1...max(1, words.count) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5 + Double(n) * 0.12) { [weak self] in
                    self?.hud.show(n == words.count ? "Hands" : "Listening", words.prefix(n).joined(separator: " "))
                    self?.hud.setLevel(Float.random(in: 0.2...0.9))
                }
            }
        }
        // Each `--do` starts its own agent, so several can run at once.
        for (n, i) in args.indices.filter({ args[$0] == "--do" && $0 + 1 < args.count }).enumerated() {
            let task = args[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1 + Double(n) * 0.5) { [weak self] in
                self?.targetApp = NSWorkspace.shared.frontmostApplication
                self?.route(task)
            }
        }
        if args.contains("--panel") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.togglePanel() }
        }
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(item("Open Hands", #selector(menuPanel), key: " ", mods: [.control, .option]))
        menu.addItem(item(listening ? "Stop listening and send" : "Talk to Hands   (hold ⌘⌥)", #selector(menuVoice)))

        let running = store.active
        if !running.isEmpty {
            menu.addItem(.separator())
            for agent in running {
                let mi = item("#\(agent.id)  \(agent.task.prefix(40))  —  \(agent.phaseName)", #selector(menuPanel))
                mi.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(paletteColors: [agent.color]).applying(.init(pointSize: 8, weight: .regular)))
                menu.addItem(mi)
            }
            menu.addItem(item("Stop all agents", #selector(menuStopAll)))
        }
        menu.addItem(.separator())

        let act = item("Let Hands click and type", #selector(menuToggleActions))
        act.state = Config.allowActions ? .on : .off
        menu.addItem(act)
        let speak = item("Speak replies", #selector(menuToggleSpeak))
        speak.state = Config.speakReplies ? .on : .off
        menu.addItem(speak)

        let modelItem = NSMenuItem(title: "Model", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        var lastBackend: AssistantBackend?
        for preset in Config.presets {
            if let lastBackend, lastBackend != preset.backend { sub.addItem(.separator()) }
            lastBackend = preset.backend
            let title = Config.isBackendAvailable(preset.backend) ? preset.label : "\(preset.label) (not found)"
            let mi = item(title, #selector(menuPreset(_:)))
            mi.representedObject = preset
            mi.state = (Config.backend == preset.backend && Config.model == preset.model) ? .on : .off
            sub.addItem(mi)
        }
        sub.addItem(.separator())
        let customTitle = Config.backend == .customAPI ? "Custom API · \(Config.customModel)…" : "Custom API (Ollama / OpenAI)…"
        let customItem = item(customTitle, #selector(menuCustomAPI))
        customItem.state = Config.backend == .customAPI ? .on : .off
        sub.addItem(customItem)
        modelItem.submenu = sub
        menu.addItem(modelItem)
        menu.addItem(item("Clear history", #selector(menuClearHistory)))
        menu.addItem(item("Permissions…", #selector(menuPermissions)))
        menu.addItem(.separator())
        menu.addItem(item("Quit Hands", #selector(menuQuit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "", mods: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = mods
        i.target = self
        return i
    }

    @objc private func menuPanel() { togglePanel() }
    @objc private func menuVoice() { listening ? finishListening() : startListening() }
    @objc private func menuStopAll() { store.active.forEach(stop) }
    @objc private func menuToggleSpeak() { Config.speakReplies.toggle(); if !Config.speakReplies { speaker.stop() } }
    @objc private func menuToggleActions() { Config.allowActions.toggle() }
    @objc private func menuPreset(_ sender: NSMenuItem) {
        if let p = sender.representedObject as? ModelPreset {
            Config.backend = p.backend
            Config.model = p.model
        }
    }

    @objc private func menuCustomAPI() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Custom OpenAI-Compatible API"
        alert.informativeText = "Works with Ollama, OpenAI, OpenRouter, LM Studio, or any compatible endpoint."
        alert.addButton(withTitle: "Use Custom API")
        alert.addButton(withTitle: "Cancel")

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 340, height: 84)

        let urlField = NSTextField(string: Config.customBaseURL)
        urlField.placeholderString = "http://127.0.0.1:11434/v1/chat/completions"
        let modelField = NSTextField(string: Config.customModel)
        modelField.placeholderString = "Model name (e.g. gpt-4o, llama3.2-vision)"
        let keyField = NSSecureTextField(string: Config.customAPIKey)
        keyField.placeholderString = "API key (optional for local Ollama)"

        [urlField, modelField, keyField].forEach {
            $0.frame = NSRect(x: 0, y: 0, width: 340, height: 22)
            stack.addArrangedSubview($0)
        }
        alert.accessoryView = stack
        if alert.runModal() == .alertFirstButtonReturn {
            Config.customBaseURL = urlField.stringValue
            Config.customModel = modelField.stringValue
            Config.customAPIKey = keyField.stringValue
            Config.backend = .customAPI
        }
    }

    @objc private func menuClearHistory() {
        History.shared.clear()
        ScreenGrabber.deleteShots()
        hud.show("Hands", "History cleared.", autoHideAfter: 2)
    }

    @objc private func menuPermissions() {
        Task { @MainActor in
            let speechOK = await SpeechListener.requestPermissions()
            if !ScreenGrabber.permitted { CGRequestScreenCaptureAccess() }
            if !AXSnapshot.trusted { AXSnapshot.promptForTrust() }
            let lines = [
                "Microphone and speech: \(speechOK ? "on" : "off")",
                "Screen recording: \(ScreenGrabber.permitted ? "on" : "off (turn on, then quit and reopen Hands)")",
                "Accessibility (needed to click and type): \(AXSnapshot.trusted ? "on" : "off")",
            ]
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Hands permissions"
            alert.informativeText = lines.joined(separator: "\n")
            alert.runModal()
        }
    }

    @objc private func menuQuit() {
        store.active.forEach(stop)
        ScreenGrabber.deleteShots()
        NSApp.terminate(nil)
    }

    // MARK: Input

    private func togglePanel() {
        if !panel.isVisible {
            let front = NSWorkspace.shared.frontmostApplication
            if front?.processIdentifier != getpid() { targetApp = front }
        }
        panel.toggle()
    }

    private func startListening() {
        guard !listening else { return }
        targetApp = NSWorkspace.shared.frontmostApplication
        guard SpeechListener.authorized else {
            hud.show("Hands", "Allow microphone and speech recognition, then try again.", autoHideAfter: 5)
            Task { @MainActor in _ = await SpeechListener.requestPermissions() }
            return
        }
        do {
            speaker.stop()
            try listener.start()
            listening = true
            hudOwner = nil
            updateIcon()
            // Esc cancels, only while listening, so the key stays the user's otherwise.
            escKey = HotKey(keyCode: KeyCodes.escape, modifiers: 0) { [weak self] pressed in
                if pressed { self?.cancelListening() }
            }
            hud.show("Listening", "")
        } catch {
            hud.show("Hands", error.localizedDescription, autoHideAfter: 6)
        }
    }

    private func finishListening() {
        guard listening else { return }
        listening = false
        escKey = nil
        updateIcon()
        hud.show("Thinking", listener.transcript)
        Task { @MainActor in
            let text = await listener.stop().trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                hud.show("Hands", "I didn't catch that.", autoHideAfter: 2)
            } else {
                route(text)
            }
            flushReports()
        }
    }

    private func cancelListening() {
        guard listening else { return }
        listening = false
        escKey = nil
        listener.cancel()
        hud.hide()
        updateIcon()
        flushReports()
    }

    // MARK: Agents

    /// Sends the user's words where they belong: to an agent waiting on their answer, else a new agent.
    private func route(_ text: String) {
        if let waiting = store.agents.last(where: { $0.phase == .waiting }) {
            hud.show("Thinking", text)
            hudOwner = waiting.id
            waiting.clearMarks()
            waiting.answer(text)
            return
        }
        let app = targetApp ?? NSWorkspace.shared.frontmostApplication
        // The agent wears its assistant's colour (Claude orange, Codex green…). Agents on screen
        // together get shifted shades of it, so no two look alike.
        let brand = AgentIdentity.forBackend(Config.backend).color
        let taken = store.active.map(\.color)
        var color = brand
        for n in 0..<12 where taken.contains(where: { $0.isClose(to: color) }) { color = brand.shiftedHue(by: 0.09 * Double(n + 1)) }
        let agent = Agent(id: nextAgentID, task: text, app: app?.processIdentifier == getpid() ? nil : app, color: color)
        nextAgentID += 1
        agent.others = { [weak self, weak agent] in
            (self?.store.active ?? []).filter { $0 !== agent }.map(\.summary)
        }
        agent.onReport = { [weak self] agent, text, marks, outcome in
            self?.report(agent, text, marks, outcome)
        }
        // When the agent starts working, its own pointer takes over from the bubble.
        watchers[agent.id] = agent.$phase.sink { [weak self] phase in
            guard let self else { return }
            if phase == .working, self.hudOwner == agent.id, !self.listening { self.hud.hide(); self.hudOwner = nil }
            DispatchQueue.main.async { self.updateIcon() }
        }
        store.agents.append(agent)
        store.agents.removeAll { !$0.isActive && $0.started < Date().addingTimeInterval(-3600) }
        hud.show("Thinking", text)
        hudOwner = agent.id
        agent.start()
    }

    private func stop(_ agent: Agent) {
        agent.stop()
        agent.clearMarks()
        if hudOwner == agent.id { hud.hide(); hudOwner = nil }
        updateIcon()
    }

    /// Shows and speaks what an agent has for the user. Held back while they're talking.
    private func report(_ agent: Agent, _ text: String, _ marks: [ResolvedMark], _ outcome: Agent.Outcome) {
        let show = { [weak self] in
            guard let self else { return }
            let many = self.store.agents.filter { $0.isActive || $0.started > Date().addingTimeInterval(-60) }.count > 1
            let title: String
            let who = AgentIdentity.forBackend(Config.backend).name   // "Claude", "Codex"… as on its pointer
            switch outcome {
            case .question: title = many ? "\(who) #\(agent.id) asks" : "\(who) asks"
            case .failed: title = many ? "\(who) #\(agent.id) hit a problem" : "\(who) hit a problem"
            default: title = many ? "\(who) #\(agent.id)" : who
            }
            // The reply appears beside the agent's own pointer; the bubble by the mouse steps aside.
            if self.hudOwner == agent.id || self.hudOwner == nil { self.hud.hide(); self.hudOwner = nil }
            agent.showReport(title: title, text, marks: marks, question: outcome == .question)
            if Config.speakReplies { self.speaker.speak(text) }
            self.updateIcon()
        }
        if listening { pendingReports.append(show) } else { show() }
    }

    private func flushReports() {
        let reports = pendingReports
        pendingReports.removeAll()
        reports.forEach { $0() }
    }

    private func updateIcon() {
        let symbol: String
        if listening { symbol = "waveform" }
        else if !store.active.isEmpty { symbol = "hand.point.up.left.and.text.fill" }
        else { symbol = "hand.point.up.left" }
        statusItem?.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Hands")
            ?? NSImage(systemSymbolName: "hand.point.up.left.fill", accessibilityDescription: "Hands")
    }
}
