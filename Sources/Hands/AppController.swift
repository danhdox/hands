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
    private var escMonitors: [Any] = []
    // Planning ahead while the user talks: Claude Code is started when they start talking, and once their
    // words settle the first step is planned, so it's ready (or nearly) when they let go.
    private var draft: Agent?
    private var warmBrain: Brain?
    private var settle: DispatchWorkItem?
    private var draftsThisTurn = 0
    private var lastEsc: Date?
    private var listening = false
    private var targetApp: NSRunningApplication?

    private let listener = SpeechListener()
    private let hud = Buddy()                      // pointer + glass bubble beside the mouse
    private let speaker = Speaker()
    private let store = AgentStore()
    private lazy var panel = HandsPanel(store: store)
    private let pill = AgentPill()                 // running agents at the top of the screen, and the edge glow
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
        Config.refreshAgyModels()
        panel.onSubmit = { [weak self] text, agent in self?.followUp(text, to: agent) }
        panel.onStop = { [weak self] agent in self?.stop(agent) }
        pill.onStop = { [weak self] agent in self?.stop(agent) }

        // Esc twice within a second stops every agent. Watched, never swallowed: Esc stays the user's key.
        let onEsc: (NSEvent) -> Void = { [weak self] e in
            guard e.keyCode == 53, !e.isARepeat else { return }
            DispatchQueue.main.async { self?.escPressed() }
        }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: onEsc) { escMonitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { onEsc($0); return $0 }) { escMonitors.append(l) }

        modifierHold.onStart = { [weak self] in self?.startListening() }
        modifierHold.onEnd = { [weak self] in self?.finishListening() }
        // A quick tap of ⌘⌥ (not held to talk) while an agent works stops the newest one.
        modifierHold.onTap = { [weak self] in
            guard let self, !self.listening, let newest = self.store.active.last else { return }
            self.stop(newest)
            self.hud.show("Hands", "Stopped.", autoHideAfter: 2)
        }
        listener.onPartial = { [weak self] text in
            guard let self, self.listening else { return }
            self.hud.show("Listening", text)
            self.wordsChanged(text)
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
        // `--then <seconds> "words"` says more words later, as if spoken (to test talking over an agent).
        for i in args.indices where args[i] == "--then" && i + 2 < args.count {
            let delay = Double(args[i + 1]) ?? 3, words = args[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.route(words) }
        }
        // `--tell <seconds> "words"` types words to the newest running agent, as if picked in the panel.
        for i in args.indices where args[i] == "--tell" && i + 2 < args.count {
            let delay = Double(args[i + 1]) ?? 3, words = args[i + 2]
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                NSLog("Hands: telling #%d \"%@\"", self.store.active.last?.id ?? 0, words)
                self.followUp(words, to: self.store.active.last)
            }
        }
        // `--esc-twice <seconds>` acts as if Esc were pressed twice then (to test stopping every agent).
        if let i = args.firstIndex(of: "--esc-twice"), i + 1 < args.count {
            DispatchQueue.main.asyncAfter(deadline: .now() + (Double(args[i + 1]) ?? 5)) { [weak self] in
                self?.escPressed()
                self?.escPressed()
            }
        }
        // `--speak "words"` plays words in as if spoken (a word every 0.25 s, then let go), to test planning
        // while talking; it prints how long after letting go the first action started.
        if let i = args.firstIndex(of: "--speak"), i + 1 < args.count {
            let words = args[i + 1].split(separator: " ").map(String.init)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self else { return }
                self.targetApp = NSWorkspace.shared.frontmostApplication
                self.listening = true
                self.draftsThisTurn = 0
                if Config.backend == .claude, Config.planWhileTalking { let b = Brain(); b.warm(); self.warmBrain = b }
                for n in 1...words.count {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25 * Double(n)) { [weak self] in
                        self?.wordsChanged(words.prefix(n).joined(separator: " "))
                    }
                }
                // A short pause, then let go; the listener takes up to 1.2 s more to settle the last words.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25 * Double(words.count) + 0.4) { [weak self] in
                    guard let self else { return }
                    let letGo = Date()
                    self.listening = false
                    self.settle?.cancel()
                    self.planAhead(words.joined(separator: " "))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                        guard let self else { return }
                        self.settle?.cancel()
                        self.route(words.joined(separator: " "))
                        guard let agent = self.store.agents.last else { return }
                        var timed = false
                        self.watchers[-1] = agent.$status.sink { status in
                            guard !timed, agent.phase == .working || !agent.isActive else { return }
                            timed = true
                            FileHandle.standardError.write(Data(String(format: "SPEAK-TIMING first action %.2fs after letting go (plan ahead %@)\n",
                                Date().timeIntervalSince(letGo), Config.planWhileTalking ? "on" : "off").utf8))
                        }
                    }
                }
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
        for backend in [AssistantBackend.claude, .agy, .codex, .gemini] {
            let available = Config.isBackendAvailable(backend)
            let bTitle = available ? backend.displayName : "\(backend.displayName) (not found)"
            let bItem = NSMenuItem(title: bTitle, action: nil, keyEquivalent: "")
            bItem.state = Config.backend == backend ? .on : .off
            let bSub = NSMenu()
            let presets = Config.presets(for: backend)
            var matched = false
            for preset in presets {
                let mi = item(preset.label, #selector(menuPreset(_:)))
                mi.representedObject = preset
                let active = (Config.backend == preset.backend && Config.model == preset.model)
                if active { matched = true }
                mi.state = active ? .on : .off
                bSub.addItem(mi)
            }
            if Config.backend == backend && !matched && !Config.model.isEmpty {
                let cur = item("\(Config.model) (custom)", #selector(menuCustomBackendModel(_:)))
                cur.representedObject = backend.rawValue
                cur.state = .on
                bSub.addItem(cur)
            }
            bSub.addItem(.separator())
            let customForBackend = item("Custom model ID…", #selector(menuCustomBackendModel(_:)))
            customForBackend.representedObject = backend.rawValue
            bSub.addItem(customForBackend)
            if backend == .agy {
                bSub.addItem(item("Refresh models", #selector(menuRefreshModels)))
            }
            bItem.submenu = bSub
            sub.addItem(bItem)
        }
        sub.addItem(.separator())
        let grokActive = Config.backend == .customAPI && Config.customBaseURL.contains("api.x.ai")
        let grokTitle = grokActive ? "Grok (xAI API) · \(Config.customModel)…" : "Grok (xAI API)…"
        let grokItem = item(grokTitle, #selector(menuGrokAPI))
        grokItem.state = grokActive ? .on : .off
        sub.addItem(grokItem)
        let customActive = Config.backend == .customAPI && !grokActive
        let customTitle = customActive ? "Custom API · \(Config.customModel)…" : "Custom API (Ollama / OpenAI)…"
        let customItem = item(customTitle, #selector(menuCustomAPI))
        customItem.state = customActive ? .on : .off
        sub.addItem(customItem)
        modelItem.submenu = sub
        menu.addItem(modelItem)
        menu.addItem(item("Instructions for Hands…", #selector(menuInstructions)))
        let speedItem = NSMenuItem(title: "Pointer speed", action: nil, keyEquivalent: "")
        let speedSub = NSMenu()
        for (label, value) in [("Fast", 0.7), ("Normal", 1.0), ("Slow, to follow along", 1.8)] {
            let mi = item(label, #selector(menuPointerSpeed(_:)))
            mi.representedObject = value
            mi.state = abs(Config.pointerGlide - value) < 0.01 ? .on : .off
            speedSub.addItem(mi)
        }
        speedItem.submenu = speedSub
        menu.addItem(speedItem)
        menu.addItem(item("Clear shared memory…", #selector(menuClearHistory)))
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

    @objc private func menuRefreshModels() {
        Config.refreshAgyModels()
    }

    @objc private func menuCustomBackendModel(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let backend = AssistantBackend(rawValue: raw) else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "\(backend.displayName) Model ID"
        alert.informativeText = "Enter any model slug supported by the \(backend.displayName) CLI (e.g. gpt-6-astra, gemini-4-neon-high, sonnet)."
        alert.addButton(withTitle: "Use Model")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: Config.backend == backend ? Config.model : "")
        field.frame = NSRect(x: 0, y: 0, width: 320, height: 22)
        alert.accessoryView = field
        if alert.runModal() == .alertFirstButtonReturn {
            Config.backend = backend
            Config.model = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    @objc private func menuGrokAPI() {
        if !Config.customBaseURL.contains("api.x.ai") {
            Config.customBaseURL = "https://api.x.ai/v1/chat/completions"
            if Config.customModel.isEmpty || Config.customModel == "llama3.2-vision" {
                Config.customModel = "grok-4"
            }
        }
        menuCustomAPI()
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

    @objc private func menuPointerSpeed(_ sender: NSMenuItem) {
        if let v = sender.representedObject as? Double { Config.pointerGlide = v }
    }

    @objc private func menuInstructions() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Instructions for Hands"
        alert.informativeText = "Every agent follows these, for example \"Always reply in one short sentence\" or \"Use Chrome, not Safari\". New agents pick up changes."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 380, height: 140)
        scroll.borderType = .bezelBorder
        let text = scroll.documentView as! NSTextView
        text.string = Config.customInstructions
        text.font = .systemFont(ofSize: 13)
        text.isRichText = false
        alert.accessoryView = scroll
        alert.window.initialFirstResponder = text
        if alert.runModal() == .alertFirstButtonReturn { Config.customInstructions = text.string }
    }

    @objc private func menuClearHistory() {
        NSApp.activate(ignoringOtherApps: true)
        let confirm = NSAlert()
        confirm.messageText = "Clear Hands' shared memory?"
        confirm.informativeText = "This deletes the shared history every agent reads, and Hands' saved screenshots. Agents forget earlier requests. It can't be undone."
        confirm.addButton(withTitle: "Clear")
        confirm.addButton(withTitle: "Cancel")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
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
            dropDraft()
            draftsThisTurn = 0
            if Config.backend == .claude, Config.planWhileTalking {
                let brain = Brain()
                brain.warm()
                warmBrain = brain
            }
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
        // Plan from what's been heard while the recogniser settles the last words (about a second).
        settle?.cancel()
        planAhead(listener.transcript)
        Task { @MainActor in
            let text = await listener.stop().trimmingCharacters(in: .whitespacesAndNewlines)
            settle?.cancel()
            if text.isEmpty {
                dropDraft()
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
        dropDraft()
        hud.hide()
        updateIcon()
        flushReports()
    }

    // MARK: Planning while the user talks

    /// After the words stop changing for a moment, plan the first step from them (at most 3 times per turn).
    private func wordsChanged(_ text: String) {
        settle?.cancel()
        guard Config.backend == .claude, Config.planWhileTalking else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.listening else { return }
            self.planAhead(text)
        }
        settle = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: item)
    }

    /// Plans the first step from these words (at most 3 times per turn), unless it already is.
    private func planAhead(_ text: String) {
        guard Config.backend == .claude, Config.planWhileTalking else { return }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard words.split(separator: " ").count >= 3, draftsThisTurn < 3, wouldStartNewAgent(words),
              !(draft?.preparedWords.map { Agent.sameWords($0, words) } ?? false) else { return }
        draftsThisTurn += 1
        if draft == nil {
            let app = targetApp
            draft = Agent(id: nextAgentID, task: words, app: app?.processIdentifier == getpid() ? nil : app,
                          color: nextColor(), brain: warmBrain ?? Brain())
            warmBrain = nil
        }
        NSLog("Hands: planning ahead from \"%@\"", words)
        draft?.prepare(words)
    }

    /// True when these words would start a new agent (not answer, steer or stop one).
    private func wouldStartNewAgent(_ text: String) -> Bool {
        if Self.isStopWord(text), !store.active.isEmpty { return false }
        if store.agents.contains(where: { $0.phase == .waiting }) { return false }
        if Self.isCorrection(text), store.active.contains(where: { $0.phase == .thinking || $0.phase == .working }) { return false }
        return true
    }

    private func dropDraft() {
        settle?.cancel()
        draft?.discard()
        draft = nil
        warmBrain?.close()
        warmBrain = nil
    }

    /// The agent's colour: its assistant's, shifted so agents on screen together never look alike.
    private func nextColor() -> NSColor {
        let brand = AgentIdentity.forBackend(Config.backend).color
        let taken = store.active.map(\.color)
        var color = brand
        for n in 0..<12 where taken.contains(where: { $0.isClose(to: color) }) { color = brand.shiftedHue(by: 0.09 * Double(n + 1)) }
        return color
    }

    // MARK: Agents

    private func escPressed() {
        let now = Date()
        defer { lastEsc = now }
        // One Esc stops a send or delete that is counting down.
        let counting = store.active.filter(\.countingDown)
        if !counting.isEmpty {
            counting.forEach(stop)
            lastEsc = nil
            hud.show("Hands", "Stopped. Nothing was sent.", autoHideAfter: 2)
            return
        }
        guard let last = lastEsc, now.timeIntervalSince(last) < 1.0 else { return }
        lastEsc = nil
        // Hands' own agents, and outside agents (Codex, Cursor, Claude Code…) working through Hands' tools.
        let mine = store.active.count
        store.active.forEach(stop)
        let n = mine + toolHost.stopAll()
        NSLog("Hands: Esc twice stopped %d agent(s) (%d outside)", n, n - mine)
        guard n > 0 else { return }
        hud.show("Hands", n == 1 ? "Stopped." : "Stopped all \(n) agents.", autoHideAfter: 2)
    }

    /// "stop", "cancel", "never mind": said on its own while an agent works.
    static func isStopWord(_ text: String) -> Bool {
        let t = text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        return ["stop", "stop it", "stop that", "cancel", "cancel that", "never mind", "nevermind", "hands stop", "stop hands"].contains(t)
    }

    /// Words that correct the task in progress rather than start a new one ("no, the other one", "actually…").
    static func isCorrection(_ text: String) -> Bool {
        let t = text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        let cues = ["no", "nope", "wait", "actually", "instead", "rather", "not ", "don't", "do not", "hold on", "sorry",
                    "i meant", "i mean", "the other", "go back", "undo", "oops", "make it", "change it", "slower", "faster", "keep going", "continue"]
        return cues.contains { cue in
            if cue.hasSuffix(" ") { return t.hasPrefix(cue) }
            guard t.hasPrefix(cue) else { return false }
            let rest = t.dropFirst(cue.count)
            return rest.isEmpty || rest.first.map { !$0.isLetter } == true
        }
    }

    /// Sends the user's words where they belong: "stop" to the newest agent, an answer to an agent waiting
    /// on one, a correction to the agent that's working (talking over it), else a new agent.
    private func route(_ text: String) {
        // A plan made while they talked only fits a new agent; anything else throws it away.
        let draft = self.draft
        self.draft = nil
        if let d = draft, !wouldStartNewAgent(text) { d.discard(); warmBrain?.close(); warmBrain = nil }
        let draftToUse = wouldStartNewAgent(text) ? draft : nil
        let working = store.active.filter { $0.phase == .thinking || $0.phase == .working }
        if Self.isStopWord(text), let newest = store.active.last {
            stop(newest)
            hud.show("Hands", "Stopped.", autoHideAfter: 2)
            return
        }
        if let waiting = store.agents.last(where: { $0.phase == .waiting }) {
            hud.show("Thinking", text)
            hudOwner = waiting.id
            waiting.clearMarks()
            waiting.answer(text)
            return
        }
        if Self.isCorrection(text), let agent = working.last {
            hud.show("Changing course", text, autoHideAfter: 2)
            agent.clearMarks()
            agent.steer(text)
            return
        }
        let app = targetApp ?? NSWorkspace.shared.frontmostApplication
        // The agent wears its assistant's colour (Claude orange, Codex green…), shifted when others are on screen.
        let agent = draftToUse ?? Agent(id: nextAgentID, task: text, app: app?.processIdentifier == getpid() ? nil : app,
                                   color: nextColor(), brain: warmBrain)
        warmBrain = nil
        nextAgentID += 1
        agent.others = { [weak self, weak agent] in
            (self?.store.active ?? []).filter { $0 !== agent }.map(\.summary)
        }
        agent.onReport = { [weak self] agent, text, marks, outcome in
            self?.report(agent, text, marks, outcome)
        }
        agent.onSpeak = { [weak self] text in self?.speaker.speak(text) }
        // When the agent starts working, its own pointer takes over from the bubble.
        watchers[agent.id] = agent.$phase.sink { [weak self] phase in
            guard let self else { return }
            if phase == .working || (phase == .waiting && agent.teaching), self.hudOwner == agent.id, !self.listening { self.hud.hide(); self.hudOwner = nil }
            DispatchQueue.main.async { self.updateIcon(); self.pill.update(self.store.active) }
        }
        store.agents.append(agent)
        store.agents.removeAll { !$0.isActive && $0.started < Date().addingTimeInterval(-3600) }
        hud.show("Thinking", text)
        hudOwner = agent.id
        if draftToUse != nil { agent.start(final: text) } else { agent.start() }
    }

    private func stop(_ agent: Agent) {
        agent.stop()
        agent.clearMarks()
        if hudOwner == agent.id { hud.hide(); hudOwner = nil }
        updateIcon()
        pill.update(store.active)
    }

    /// Typed in the panel. With an agent picked there, the words go to it: an answer if it's waiting,
    /// else a change of course (like talking over it). Otherwise they're routed like speech.
    private func followUp(_ text: String, to agent: Agent?) {
        guard let agent, agent.isActive else { return route(text) }
        if Self.isStopWord(text) { stop(agent); return }
        agent.clearMarks()
        if agent.phase == .waiting { agent.answer(text) } else { agent.steer(text) }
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
