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
    private(set) var task: String
    let color: NSColor
    let started = Date()
    @Published fileprivate(set) var phase: Phase = .thinking
    @Published private(set) var status = "Thinking"
    /// A send or delete is counting down on screen; Esc stops it.
    @Published private(set) var countingDown = false
    /// Teaching the user: it points at each step and waits for their own click; it never acts.
    private(set) var teaching = false

    private(set) var pid: pid_t?
    private(set) var windowID: CGWindowID?
    private let brain: Brain
    private let overlay = OverlayController()
    private let cursor: AgentCursor
    private var job: Task<Void, Never>?

    /// Called when the agent has something for the user: an answer, a question, or a result.
    var onReport: ((Agent, String, [ResolvedMark], Outcome) -> Void)?
    /// Short descriptions of the other running agents, for shared awareness.
    var others: (() -> [String])?
    /// Speaks a teaching step aloud (the app's speaker), when replies are spoken.
    var onSpeak: ((String) -> Void)?

    /// Agent colours. Claude's own pointer (Claude Code using Hands) is orange, so agents never are.
    static let palette: [NSColor] = [.systemBlue, .systemPink, .systemGreen, .systemPurple, .systemTeal, .systemIndigo, .systemRed]

    /// A first step planned from the user's words while they were still talking (see `prepare`).
    private struct Head { var window: WindowInfo?; var shot: Shot; var items: [AXItem]; var reply: Reply }
    private var head: Task<Head, Error>?
    private var headWords = ""
    private var headDone = false

    init(id: Int, task: String, app: NSRunningApplication?, color: NSColor? = nil, brain: Brain? = nil) {
        self.id = id
        self.task = task
        self.brain = brain ?? Brain()
        self.color = color ?? Agent.palette[(id - 1) % Agent.palette.count]
        pid = app?.processIdentifier
        if let pid { windowID = Windows.front(of: pid)?.id }
        cursor = AgentCursor(color: self.color, identity: AgentIdentity.forBackend(Config.backend))
        overlay.color = self.color
        teaching = Agent.isTeach(task)
    }

    /// Everything the user said to this agent: the task and any changes of course or answers.
    private var userWords: String { ([task] + said).joined(separator: " ") }
    private var said: [String] = []

    /// The user's own words ask to send, post or delete something. Only then may a countdown stand in
    /// for asking first (a model can't grant itself that by filling in `countdown`).
    static func asksToSendOrDelete(_ words: String) -> Bool {
        let t = words.lowercased()
        return ["send", "post", "reply", "email", "message", "text ", "tweet", "publish", "share",
                "delete", "remove", "trash", "bin", "erase", "clear out", "get rid of"].contains { t.contains($0) }
    }

    /// "teach me…", "show me how…", "walk me through…": the user wants to do it themselves.
    static func isTeach(_ text: String) -> Bool {
        let t = text.lowercased()
        return ["teach me", "show me how", "walk me through", "help me learn", "how do i do this myself"].contains { t.contains($0) }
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

    /// Plans the first step from what the user has said so far, while they're still talking:
    /// looks at the window and asks the brain, but does nothing on screen until `start(final:)`.
    func prepare(_ words: String) {
        head?.cancel()
        headWords = words
        headDone = false
        head = Task { [weak self] in
            guard let self else { throw CancellationError() }
            let t0 = Date()
            let (window, shot, items, situation) = try await self.observe()
            let t1 = Date()
            let reply = try await self.brain.ask(question: "The user said (speech transcript, may have errors): \(words)",
                                                 shot: shot, elements: items, situation: situation)
            NSLog("Hands #%d timing (planned ahead): look %.2fs, think %.2fs (%@)", self.id, t1.timeIntervalSince(t0), Date().timeIntervalSince(t1), Config.backend.rawValue)
            self.headDone = true
            return Head(window: window, shot: shot, items: items, reply: reply)
        }
    }

    /// The words the first step is being planned from, if any.
    var preparedWords: String? { head == nil ? nil : headWords }

    /// Starts with the user's final words. A plan made from the same words is used as it is; one made
    /// from fewer words is corrected in the same conversation; one still running on other words is dropped.
    func start(final words: String) {
        task = words
        teaching = Agent.isTeach(words)
        guard head != nil else { return start() }
        History.shared.add(.user, words, agent: id)
        if Agent.sameWords(words, headWords) {
            job?.cancel()
            job = Task { [weak self] in await self?.loop("", usingHead: true) }
        } else if headDone {
            head = nil
            run("The user kept talking. Their full words (speech transcript, may have errors): \"\(words)\". Plan for that instead of what you planned above.")
        } else {
            head?.cancel()
            head = nil
            brain.cancel()   // the half-made plan is thrown away; the next ask starts a fresh conversation
            run("The user said (speech transcript, may have errors): \(words)")
        }
    }

    /// Throws away a plan nobody used (the user said something else, or cancelled).
    func discard() {
        head?.cancel()
        head = nil
        job?.cancel()
        brain.close()
    }

    static func sameWords(_ a: String, _ b: String) -> Bool {
        let norm = { (s: String) in
            s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
        }
        return norm(a) == norm(b)
    }

    /// The user's answer to this agent's question; continues the same conversation.
    func answer(_ text: String) {
        said.append(text)
        History.shared.add(.user, text, agent: id)
        run("The user replied: \(text)")
    }

    func stop() {
        head?.cancel()
        head = nil
        job?.cancel()
        brain.cancel()
        finish(.stopped, "Stopped")
    }

    /// The user talked over a working agent: drop the step in flight and re-plan with their words,
    /// in the same conversation.
    func steer(_ text: String) {
        said.append(text)
        History.shared.add(.user, text, agent: id)
        job?.cancel()
        brain.cancel()
        status = "Changing course"
        cursor.say(text)
        run("The user interrupted you while you worked (speech transcript, may have errors): \"\(text)\". Their words win over your plan: look at the screen again and continue the task their way. If they asked a question, answer it.")
    }

    func clearMarks() { overlay.clear() }

    /// Shows the agent's reply or question beside its own pointer, at its work (or the first mark),
    /// and leaves it up long enough to read. Questions stay until answered (or a minute).
    func showReport(title: String, _ text: String, marks: [ResolvedMark], question: Bool) {
        let spot = marks.first(where: { $0.kind != .note })?.anchor
        cursor.present(title: title, text, at: spot, linger: question ? 60 : AgentCursor.readingTime(text))
    }

    private func run(_ prompt: String) {
        job?.cancel()
        job = Task { [weak self] in await self?.loop(prompt) }
    }

    private func finish(_ phase: Phase, _ status: String) {
        self.phase = phase
        self.status = status
        brain.close()   // the conversation is saved; nothing is kept running for a finished agent
        if phase == .stopped { cursor.hide() }   // otherwise the reply is shown at the cursor first
    }

    // MARK: Loop

    /// The agent's window as it is now: a screenshot, its accessibility elements and where it is.
    private func observe() async throws -> (WindowInfo?, Shot, [AXItem], Situation) {
        let t0 = Date()
        let window = currentWindow()
        let t1 = Date()
        let shot: Shot
        if let window, !Windows.isFrontmost(window) {
            shot = try await ScreenGrabber.capture(window: window.id)
        } else {
            shot = try await ScreenGrabber.capture(displayAt: window.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) })
        }
        let t2 = Date()
        let items = pid.map { AXSnapshot.collect(pid: $0, within: shot.bounds, window: window?.frame, windowID: window?.id) } ?? []
        NSLog("Hands #%d look: window %.2fs, capture %.2fs (%@), elements %.2fs", id, t1.timeIntervalSince(t0), t2.timeIntervalSince(t1),
              shot.windowOnly ? "window" : "display", Date().timeIntervalSince(t2))
        let situation = Situation(agent: id, appName: window?.app ?? appName, windowTitle: window?.title ?? "",
                                  windowID: window?.id, background: !(window.map(Windows.isFrontmost) ?? true),
                                  otherAgents: others?() ?? [])
        return (window, shot, items, situation)
    }

    /// What appeared and went away since the last look, so the model needn't compare two long lists itself.
    static func changes(from old: [AXItem], to new: [AXItem]) -> String? {
        guard !old.isEmpty else { return nil }
        func names(_ items: [AXItem]) -> [String] { items.filter { !$0.title.isEmpty }.map { "\($0.role) \"\($0.title.prefix(60))\"" } }
        let a = Set(names(old)), b = Set(names(new))
        let came = names(new).filter { !a.contains($0) }.prefix(12), went = names(old).filter { !b.contains($0) }.prefix(12)
        if came.isEmpty && went.isEmpty { return "Since your last look no named element appeared or went away." }
        var parts: [String] = []
        if !came.isEmpty { parts.append("new: " + came.joined(separator: ", ")) }
        if !went.isEmpty { parts.append("gone: " + went.joined(separator: ", ")) }
        return "Since your last look, " + parts.joined(separator: "; ") + "."
    }

    private func loop(_ firstPrompt: String, usingHead: Bool = false) async {
        var lastItems: [AXItem] = []
        var prompt = firstPrompt
        var failures = 0
        do {
            var step = -1
            while step + 1 < (teaching ? 30 : Config.maxActSteps) {
                step += 1
                try Task.checkCancellation()
                phase = step == 0 ? .thinking : .working
                if step == 0 { status = "Thinking" }
                cursor.think(true)

                let window: WindowInfo?, shot: Shot, items: [AXItem], reply: Reply
                var early: EarlyRunner?
                if step == 0, usingHead, let head {
                    // Planned while the user was still talking.
                    let h = try await head.value
                    self.head = nil
                    (window, shot, items, reply) = (h.window, h.shot, h.items, h.reply)
                } else {
                    let situation: Situation
                    let t0 = Date()
                    (window, shot, items, situation) = try await observe()
                    if step > 0, let change = Agent.changes(from: lastItems, to: items) { prompt += "\n\n" + change }
                    lastItems = items
                    let t1 = Date()
                    if Config.allowActions, !teaching, [.claude, .codex, .agy, .gemini].contains(Config.backend) {
                        // Act on each action the moment the model has written it, while the rest streams in.
                        let (feed, cont) = AsyncStream<Action>.makeStream()
                        let runner = EarlyRunner(agent: self, ctx: ActionContext(pid: pid ?? 0, windowID: window?.id, shot: shot, items: items))
                        early = runner
                        async let ran: Void = runner.run(feed)
                        do {
                            reply = try await brain.ask(question: prompt, shot: shot, elements: items, situation: situation,
                                                        onAction: { cont.yield($0) })
                        } catch {
                            cont.finish()
                            await ran
                            throw error
                        }
                        cont.finish()
                        await ran
                        if runner.count > 0 {
                            NSLog("Hands #%d ran %d action(s) while the reply was still coming", id, runner.count)
                        }
                    } else {
                        reply = try await brain.ask(question: prompt, shot: shot, elements: items, situation: situation)
                    }
                    NSLog("Hands #%d timing: look %.2fs, think %.2fs (%@)", id, t1.timeIntervalSince(t0), Date().timeIntervalSince(t1), Config.backend.rawValue)
                }
                try Task.checkCancellation()
                NSLog("Hands #%d step %d: %@ actions=%d done=%@ countdown=%@ teach=%@", id, step, reply.say, reply.actions?.count ?? 0,
                      String(describing: reply.done), reply.countdown ?? "-", String(describing: reply.teach))

                let ctx = ActionContext(pid: pid ?? 0, windowID: window?.id, shot: shot, items: items)
                let marks = Agent.resolve(reply, ctx: ctx)

                if let q = reply.confirm, !q.isEmpty {
                    History.shared.add(.hands, q, agent: id)
                    phase = .waiting
                    status = q
                    show(marks)
                    onReport?(self, q, marks, .question)
                    return
                }
                // Teaching (from the user's words, or the model's when it gives no actions: strict schemas make
                // weaker models fill in every field).
                if reply.teach == true, Agent.isTeach(userWords) || (reply.actions ?? []).isEmpty { teaching = true }
                if teaching {
                    // The user does each step: point at it, wait for their own click there, then look again.
                    guard reply.done != true, let target = marks.first(where: { $0.kind != .note }) else {
                        History.shared.add(.hands, reply.say, agent: id)
                        finish(.done, reply.say)
                        show(marks)
                        onReport?(self, reply.say, marks, reply.done == true ? .finished : .answer)
                        return
                    }
                    History.shared.add(.hands, reply.say, agent: id)
                    phase = .waiting
                    status = reply.say
                    overlay.show(marks)
                    cursor.present(title: "Your turn", reply.say, at: target.anchor, linger: nil)
                    if Config.speakReplies { onSpeak?(reply.say) }
                    let clicked = try await waitForUserClick(on: target)
                    overlay.clear()
                    guard clicked else {
                        let msg = "I'll stop the lesson here. Ask me to pick it up again."
                        History.shared.add(.hands, msg, agent: id)
                        finish(.done, msg)
                        onReport?(self, msg, [], .finished)
                        return
                    }
                    History.shared.add(.did, "the user clicked it", agent: id)
                    phase = .thinking
                    status = "Next step"
                    try await Task.sleep(nanoseconds: 900_000_000)   // let the app react to their click
                    prompt = "The user clicked where you showed them. Here is the screen now. Show the next step the same way (teach true, one click mark), or set done if they've finished."
                    continue
                }
                var actions = Config.allowActions ? (reply.actions ?? []) : []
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
                if let label = reply.countdown?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty,
                   Agent.asksToSendOrDelete(userWords) {
                    // A send or delete the user asked for: a few seconds on screen to stop it, then it happens.
                    try await countdown(label, near: marks.first?.anchor ?? ActionFeedback.windowAnchor(ctx))
                    actions = actions.map { var a = $0; a.confirmed = true; return a }
                    History.shared.add(.did, "\(label.lowercased()) after a \(Config.countdownSeconds) s countdown", agent: id)
                }
                // Actions that already ran while the reply streamed in aren't run again.
                var notes: [String] = early?.notes ?? []
                var current = early?.ctx ?? ctx
                var failed = early?.failed ?? false
                for action in actions.dropFirst(early?.count ?? 0) where !failed {
                    try Task.checkCancellation()
                    do {
                        notes.append(try await runOne(action, current: &current))
                    } catch let e as HandsError {
                        // Tell the model what went wrong and let it look again, rather than giving up.
                        notes.append("couldn't \(action.type): \(e.localizedDescription)")
                        failed = true
                    }
                }
                History.shared.add(.did, notes.joined(separator: ", "), agent: id)
                if failed {
                    NSLog("Hands #%d: %@", id, notes.last ?? "")
                    failures += 1
                    if failures >= 3 { throw HandsError.message("I kept running into problems, so I stopped. \(notes.last ?? "")") }
                    prompt = "\(notes.joined(separator: "; ")). Look at the screen again and try another way, or set done if you can't."
                    if notes.last?.contains("BLOCKED") == true {
                        prompt += " Hands blocks sends and deletes that weren't confirmed. If the user clearly asked for this send or delete, do that step again with `countdown` set (\"Sending\", \"Deleting\"); otherwise ask with `confirm`."
                    }
                    continue
                }
                failures = 0
                // A "done" written alongside actions was decided before seeing what they did: typing and keys can
                // go nowhere in a background window, and a click can hit the wrong thing. One more look checks it.
                if reply.done == true, !actions.isEmpty {
                    try await settle()
                    prompt = "Done: \(notes.joined(separator: "; ")). You set done before seeing the result. Here is your window now: check it against the task. If it's finished, set done and report the result; if not, fix it (typing and keys may not reach a background window; clicking its buttons works)."
                    continue
                }
                if reply.done == true {
                    History.shared.add(.hands, reply.say, agent: id)
                    finish(.done, reply.say)
                    onReport?(self, reply.say, [], .finished)
                    return
                }
                try await settle()
                prompt = "Done: \(notes.joined(separator: "; ")). Here is your window now. Continue the task, or set done if it's finished."
            }
            let msg = "I've stopped after \(Config.maxActSteps) rounds. Ask me to keep going if you want."
            History.shared.add(.hands, msg, agent: id)
            finish(.done, msg)
            onReport?(self, msg, [], .finished)
        } catch is CancellationError {
            // stop() or steer() already updated the state.
        } catch {
            // A stop or steer ends the step in flight with an error; that's not a failure to report.
            guard phase != .stopped, !Task.isCancelled else { return }
            NSLog("Hands #%d error: %@", id, error.localizedDescription)
            History.shared.add(.hands, error.localizedDescription, agent: id)
            finish(.failed, error.localizedDescription)
            onReport?(self, error.localizedDescription, [], .failed)
        }
    }

    /// Shows "Sending in 3… Esc to stop" and counts down. Stopping the agent cancels it (and the send).
    private func countdown(_ label: String, near spot: CGPoint?) async throws {
        countingDown = true
        defer { countingDown = false }
        if let spot { cursor.move(to: spot) }
        for n in stride(from: Config.countdownSeconds, to: 0, by: -1) {
            status = "\(label) in \(n)… Esc to stop"
            cursor.say(status)
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        status = "\(label)…"
        cursor.say(status)
    }

    /// Waits for the user's own click on the spot (2 minutes at most). Clicks elsewhere get a nudge
    /// toward it. Only watches: the click goes to their app as usual.
    private func waitForUserClick(on mark: ResolvedMark) async throws -> Bool {
        let hit = mark.rect.width > 4 ? mark.rect.insetBy(dx: -16, dy: -16)
                                      : CGRect(x: mark.anchor.x - 34, y: mark.anchor.y - 34, width: 68, height: 68)
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        final class Wait { var monitor: Any?; var done = false; var cont: CheckedContinuation<Bool, Never>? }
        let wait = Wait()
        let end: @MainActor (Bool) -> Void = { result in
            guard !wait.done else { return }
            wait.done = true
            if let m = wait.monitor { NSEvent.removeMonitor(m) }
            wait.monitor = nil
            wait.cont?.resume(returning: result)
        }
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                wait.cont = cont
                wait.monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] e in
                    let loc = NSEvent.mouseLocation
                    let p = CGPoint(x: loc.x, y: primaryTop - loc.y)   // to global top-left, like the marks
                    MainActor.assumeIsolated {
                        if hit.contains(p) { self?.cursor.say("There."); end(true) }
                        else { self?.cursor.say(Agent.nudge(from: p, to: mark.anchor)) }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 120) { end(false) }
            }
        } onCancel: {
            DispatchQueue.main.async { end(false) }
        }
        try Task.checkCancellation()
        return result
    }

    /// "A little more to the left", toward the spot from where they clicked.
    static func nudge(from p: CGPoint, to t: CGPoint) -> String {
        let dx = t.x - p.x, dy = t.y - p.y
        let far = hypot(dx, dy) > 160
        let way = abs(dx) > abs(dy) ? (dx > 0 ? "to the right" : "to the left") : (dy > 0 ? "lower" : "higher")
        return far ? "Not quite. Look for the ring, \(way)." : "A little \(way)."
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

    /// Runs one action of a step. After switching apps or windows, later actions go to the new one.
    /// A click carries its element's title in `text` as a check. Models sometimes take an id one off
    /// (#13 "4" for the "5" button); when the id's title doesn't match and exactly one element has that
    /// title, the click goes to that one.
    static func matchTitle(_ action: Action, in ctx: ActionContext) -> Action {
        guard action.type.contains("click"), let id = action.element,
              let want = action.text?.trimmingCharacters(in: .whitespaces).lowercased(), !want.isEmpty,
              let item = ctx.items.first(where: { $0.id == id }), item.title.lowercased() != want else { return action }
        let matches = ctx.items.filter { $0.title.lowercased() == want }
        guard matches.count == 1 else { return action }
        NSLog("Hands: click on #%d \"%@\" moved to #%d \"%@\"", id, item.title, matches[0].id, matches[0].title)
        var a = action
        a.element = matches[0].id
        return a
    }

    fileprivate func runOne(_ action: Action, current: inout ActionContext) async throws -> String {
        let note = try await perform(action, ctx: current)
        if action.type == "open_app" || action.type == "use_window" || pid != current.pid {
            current = ActionContext(pid: pid ?? 0, windowID: windowID, shot: current.shot, items: [])
        }
        // Clicks already waited for the window to react; other actions get a short beat.
        try await Task.sleep(nanoseconds: action.type.contains("click") ? 60_000_000 : 150_000_000)
        return note
    }

    private func perform(_ action: Action, ctx: ActionContext) async throws -> String {
        switch action.type {
        case "open_app":
            let name = action.text ?? ""
            let app = try await AppLocator.open(named: name)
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
        case "select", "format":
            guard let element = TextFormat.textElement(action, ctx: ctx) else {
                throw HandsError.message("I couldn't find a text field to \(action.type) in.")
            }
            _ = try await ActionFeedback.before(action, ctx: ctx, cursor: cursor, color: color,
                                                label: ActionFeedback.label(for: action, in: ctx))
            if action.type == "select" { return try TextFormat.select(action.text ?? "", in: element) }
            let title = ctx.windowID.flatMap { Windows.find($0)?.title } ?? ""
            return try TextFormat.format(action.text ?? "bold", in: element, pid: ctx.pid, windowTitle: title)
        default:
            let action = Agent.matchTitle(action, in: ctx)
            // Show it on screen first (move there, then the click ring, drag trail, keycap, typed text…).
            let shown = try await ActionFeedback.before(action, ctx: ctx, cursor: cursor, color: color,
                                                        label: ActionFeedback.label(for: action, in: ctx))
            let note: String
            do { note = try await ActionRunner.perform(action, in: ctx) }
            catch {
                ActionFeedback.after(action, at: shown, ctx: ctx, cursor: cursor, color: color, error: error.localizedDescription)
                throw error
            }
            ActionFeedback.after(action, at: shown, ctx: ctx, cursor: cursor, color: color, error: nil)
            // Commands that make a new window: follow it.
            let lower = ((action.text ?? "") + (action.keys ?? "")).lowercased()
            if (action.type == "menu" && lower.contains("new")) || lower == "cmd+n" {
                try await Task.sleep(nanoseconds: 400_000_000)
                windowID = nil
            }
            return note
        }
    }

    /// Waits for the agent's window to stop changing before the next look (a page loading, a sheet
    /// sliding in), rather than a fixed pause: quick when the app is quick, patient when it isn't.
    private func settle() async throws {
        let t0 = Date()
        defer { NSLog("Hands #%d settled in %.2fs", id, Date().timeIntervalSince(t0)) }
        try await Task.sleep(nanoseconds: 120_000_000)
        guard let id = currentWindow()?.id, var last = try? await ScreenGrabber.image(window: id) else {
            try await Task.sleep(nanoseconds: 300_000_000)
            return
        }
        let end = Date().addingTimeInterval(1.0)
        while Date() < end {
            try await Task.sleep(nanoseconds: 90_000_000)
            guard let now = try? await ScreenGrabber.image(window: id) else { return }
            let b = now.1
            if ScreenGrabber.change(last, now, around: CGPoint(x: b.midX, y: b.midY), radius: max(b.width, b.height) / 2) <= 0.002 { return }
            last = now
        }
    }

    private func show(_ marks: [ResolvedMark]) {
        overlay.show(marks)
        overlay.clear(after: Config.marksLinger)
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

/// An agent's own pointer on screen, in its colour. It glides like a hand on a mouse, on a slight
/// arc with natural timing, and shows what the agent is doing and its reply in a glass card
/// beside it, long enough to read. Drawn on top of everything; never moves the real mouse.
@MainActor
final class AgentCursor {
    private let panel: NSPanel
    private let arrow: CAShapeLayer
    private let card: NSView
    private let titleLabel = NSTextField(labelWithString: "")
    private let bodyText = RevealText()
    private let dot = NSView()
    private let color: NSColor
    let identity: AgentIdentity?
    private let badge: NSView
    private var cardBlur: NSView?
    private var cardSheen: NSView?
    private var grabbing = false
    private var needsTransform = false
    private var link: CADisplayLink?
    private lazy var linkProxy = LinkProxy { [weak self] in self?.step() }
    private var lastTick: CFTimeInterval = 0
    // A pen stroke being traced (Cocoa global points), so the pointer draws the mark it is making.
    private var tracePts: [CGPoint] = []
    private var traceLen: [CGFloat] = []
    private var traceStart: CFTimeInterval = 0
    private var traceTime: CFTimeInterval = 0
    private var traceInk: ((Double) -> Void)?
    // The card eases to its new size instead of jumping.
    private var cardSize: CGSize = .zero
    private var cardTarget: CGSize = .zero
    private var cardVel: CGSize = .zero
    private var cardHeader: CGFloat = 0
    private var position: CGPoint?          // tip, Cocoa global (bottom-left origin)
    private var goal: CGPoint = .zero
    private var angle: CGFloat = 0          // current lean of the pointer, radians
    // The current glide: a gently curved path from `from` to `goal`, timed like a hand on a mouse.
    private var from: CGPoint = .zero
    private var bend: CGPoint = .zero       // the curve's control point
    private var glideStart: CFTimeInterval = 0
    private var glideTime: CFTimeInterval = 0
    private var velocity: CGPoint = .zero   // points per second, for the lean
    // Speed kept from a glide that was redirected part-way, so the new path leaves at the pace
    // the pointer already had instead of stopping and starting again. Zero for a move from rest.
    private var carry: CGPoint = .zero
    // Places on screen the card must not cover (Cocoa global), such as the thing being marked.
    private var avoidRects: [CGRect] = []
    private var thinking = false
    /// The system's Reduce Motion setting: glides go straight and quicker, and nothing idles.
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private var hideWork: DispatchWorkItem?
    private let size = CGSize(width: 680, height: 520)
    private let tip = CGPoint(x: 340, y: 260)   // where the tip sits inside the panel (room for the card above or below)
    private var cardOnLeft = false
    private var cardAbove = false      // near the bottom of the screen (the Dock), the card goes above the pointer

    /// `identity` badges the pointer with the agent's icon and themes its card (Claude, Codex, Antigravity…).
    init(color: NSColor, identity: AgentIdentity? = nil) {
        self.color = color
        self.identity = identity
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        // The card is light frosted glass with dark text in either system appearance; following dark mode
        // turned it mid-grey with grey text that was hard to read.
        panel.appearance = NSAppearance(named: .aqua)

        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        arrow = PointerShape.layer(color: color)
        arrow.bounds = CGRect(origin: .zero, size: PointerShape.size)
        arrow.position = tip
        root.layer?.addSublayer(arrow)

        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = identity == nil ? .secondaryLabelColor : color.blended(withFraction: 0.25, of: .black) ?? color
        bodyText.font = .systemFont(ofSize: 13, weight: .regular)
        bodyText.textColor = NSColor(calibratedWhite: 0.1, alpha: 1)
        dot.wantsLayer = true
        dot.layer?.backgroundColor = color.cgColor
        dot.layer?.cornerRadius = 3.5
        // Frosted glass with no rim: the background blurs through, the edge is defined only by a soft shadow.
        let shell = NSView()                       // carries the shadow
        shell.wantsLayer = true
        shell.shadow = {
            let sh = NSShadow()
            sh.shadowColor = NSColor.black.withAlphaComponent(0.14)
            sh.shadowBlurRadius = 14
            sh.shadowOffset = NSSize(width: 0, height: -4)
            return sh
        }()
        let v = NSVisualEffectView()               // the blur, clipped to the rounded shape
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        v.wantsLayer = true
        v.layer?.cornerRadius = 14
        v.layer?.cornerCurve = .continuous
        v.layer?.masksToBounds = true
        v.autoresizingMask = [.width, .height]
        let sheen = NSView()                       // a light wash so it reads as clear glass, not grey
        sheen.wantsLayer = true
        sheen.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.55).cgColor
        sheen.autoresizingMask = [.width, .height]
        v.addSubview(sheen)
        shell.addSubview(v)
        [dot, titleLabel, bodyText].forEach(shell.addSubview)
        card = shell
        cardBlur = v
        cardSheen = sheen
        card.isHidden = true
        root.addSubview(card)

        // The agent's badge: its mark alone, in its colour, riding just behind the pointer.
        let disc = NSImageView(frame: NSRect(x: tip.x + 12, y: tip.y - 37, width: 18, height: 18))
        disc.image = identity?.mark
        disc.imageScaling = .scaleProportionallyUpOrDown
        disc.wantsLayer = true
        disc.shadow = {
            let sh = NSShadow()
            sh.shadowColor = NSColor.black.withAlphaComponent(0.28)
            sh.shadowBlurRadius = 2
            sh.shadowOffset = NSSize(width: 0, height: -1)
            return sh
        }()
        disc.isHidden = identity == nil
        badge = disc
        root.addSubview(disc)
        panel.contentView = root
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
    }

    /// Holding something (a drag): the pointer tightens slightly until let go.
    func grab(_ on: Bool) {
        grabbing = on
        needsTransform = true
        startTimer()
    }

    /// Shows the text being typed in the pointer's card, word by word, in the time the typing takes.
    func typeOut(_ text: String) {
        let shown = String(text.prefix(80)) + (text.count > 80 ? "…" : "")
        guard !shown.isEmpty else { return }
        layoutCard(title: nil, body: "Typing “" + shown + "”", maxLines: 2,
                   duration: max(0.35, AgentCursor.typeOutTime(text)))
    }

    var isVisible: Bool { position != nil }

    /// A one-line status while working.
    /// The badge already says who this is, so the card shows only what it's doing.
    func say(_ text: String) {
        layoutCard(title: nil, body: text, maxLines: 2)
    }

    /// Seconds the typing shown by `typeOut` takes.
    static func typeOutTime(_ text: String) -> TimeInterval {
        let n = min(text.count, 80)
        return n == 0 ? 0 : Double(n) * min(0.03, 0.6 / Double(n))
    }

    /// A reply or question, shown beside the pointer and left up long enough to read.
    func present(title: String, _ text: String, at cgPoint: CGPoint?, linger: TimeInterval?) {
        if let cgPoint { move(to: cgPoint) }
        else if position == nil {
            let m = NSEvent.mouseLocation
            appear(at: CGPoint(x: m.x + 40, y: m.y - 30))
        }
        layoutCard(title: title == identity?.name ? nil : title, body: text, maxLines: 8)
        hideWork?.cancel()
        if let linger {
            let work = DispatchWorkItem { [weak self] in self?.hide() }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + linger, execute: work)
        }
    }

    /// Reading time for a message: about 3 words a second, never less than 5 seconds.
    static func readingTime(_ text: String) -> TimeInterval {
        max(5, Double(text.split(separator: " ").count) / 3.0 + 2.5)
    }

    private func layoutCard(title: String?, body: String, maxLines: Int, duration: Double? = nil) {
        guard !body.isEmpty else { card.isHidden = true; return }
        let maxW: CGFloat = 260
        let fits = bodyText.measure(body, width: maxW, maxLines: maxLines)
        let bodyW = min(maxW, fits.width + 2), bodyH = fits.height
        let pad: CGFloat = 12
        cardHeader = title == nil ? 0 : 17
        titleLabel.stringValue = title ?? ""
        titleLabel.sizeToFit()
        titleLabel.isHidden = title == nil
        dot.isHidden = title == nil || identity != nil
        let w = max(bodyW, title == nil ? 0 : titleLabel.frame.width + 14) + pad * 2
        let h = bodyH + cardHeader + pad * 2 - 2
        bodyText.frame.size = CGSize(width: maxW, height: bodyH + 4)
        let first = card.isHidden || cardLeaving
        cardLeaving = false
        bodyText.set(body, width: maxW, maxLines: maxLines, duration: duration, fresh: first)
        cardTarget = CGSize(width: w, height: h)
        if first {
            cardSize = cardTarget
            cardVel = .zero
            card.isHidden = false
            card.alphaValue = 0
            NSAnimationContext.runAnimationGroup { $0.duration = 0.22; card.animator().alphaValue = 1 }
        }
        // A new size can make the card reach something it was told to keep clear, so choose its side again.
        if !avoidRects.isEmpty, position != nil { place() }
        applyCard()
        startTimer()
    }

    /// Puts the card away while the pen draws. A card riding along would hop from side to side to keep off
    /// the mark, and the mark's own label already says what it is. The next `say` or `present` brings it back.
    func tuckCard() {
        guard !card.isHidden, !cardLeaving else { return }
        cardLeaving = true
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.12; card.animator().alphaValue = 0 },
                                             completionHandler: { [weak self] in MainActor.assumeIsolated {
                                                 guard let self, self.cardLeaving else { return }
                                                 self.cardLeaving = false
                                                 self.card.isHidden = true
                                             } })
    }
    private var cardLeaving = false

    /// Keeps the card off these places (global CoreGraphics rects, top-left origin, as `move(to:)` takes),
    /// such as the thing being circled, so the status never hides what it is about. Pass an empty
    /// array to go back to the usual below-right spot. Cleared when the pointer hides.
    func avoid(_ rects: [CGRect]) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        // A little margin, because a mark's stroke and glow sit just outside its rect.
        avoidRects = rects.filter { !$0.isNull && !$0.isInfinite }.map {
            CGRect(x: $0.minX, y: primaryHeight - $0.maxY, width: $0.width, height: $0.height).insetBy(dx: -6, dy: -6)
        }
        if position != nil { place() }
    }

    /// A quiet sign that the agent is thinking: the badge (or the bare arrow) breathes slowly.
    /// Core Animation runs it, so it costs no display link; the next move, tap or hide ends it.
    func think(_ on: Bool) {
        let layer: CALayer? = identity == nil ? arrow : badge.layer
        guard on else {
            if thinking { thinking = false; layer?.removeAnimation(forKey: "think") }
            return
        }
        guard !thinking, position != nil, !reduceMotion else { return }
        thinking = true
        let breathe = CABasicAnimation(keyPath: "opacity")
        breathe.fromValue = 1
        breathe.toValue = 0.5
        breathe.duration = 1.2
        breathe.autoreverses = true
        breathe.repeatCount = .infinity
        breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer?.add(breathe, forKey: "think")
    }

    /// The card's corner inside the panel for a given side of the pointer.
    private func cardOrigin(left: Bool, above: Bool, size s: CGSize) -> CGPoint {
        CGPoint(x: left ? tip.x - 14 - s.width : tip.x + (identity == nil ? 18 : 38),
                y: above ? tip.y + 16 : tip.y - 22 - s.height)
    }

    /// Places the card and its contents for the card's current (easing) size.
    private func applyCard() {
        let w = cardSize.width, h = cardSize.height
        let pad: CGFloat = 12
        card.frame = NSRect(origin: cardOrigin(left: cardOnLeft, above: cardAbove, size: cardSize), size: cardSize)
        cardBlur?.frame = NSRect(x: 0, y: 0, width: w, height: h)
        cardSheen?.frame = NSRect(x: 0, y: 0, width: w, height: h)
        bodyText.frame.origin = CGPoint(x: pad, y: h - pad - cardHeader - bodyText.frame.height + 3)
        dot.frame = NSRect(x: pad, y: h - pad - 9, width: 7, height: 7)
        titleLabel.frame = NSRect(x: identity == nil ? pad + 12 : pad, y: h - pad - 13, width: titleLabel.frame.width + 4, height: 15)
    }

    /// Follows a pen stroke (global CoreGraphics points) over `duration`, with the pen's easing,
    /// so the pointer draws the mark as it appears.
    func trace(_ points: [CGPoint], duration: Double, ink: ((Double) -> Void)? = nil) {
        guard points.count > 1, position != nil else { ink?(1); return }
        think(false)
        tuckCard()
        finishInk()
        traceInk = ink
        ink?(0)
        hideWork?.cancel()
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        tracePts = points.map { CGPoint(x: $0.x, y: primaryHeight - $0.y) }
        var run: CGFloat = 0
        traceLen = [0]
        for (a, b) in zip(tracePts, tracePts.dropFirst()) { run += hypot(b.x - a.x, b.y - a.y); traceLen.append(run) }
        traceStart = CACurrentMediaTime()
        traceTime = duration
        goal = tracePts.last!
        glideTime = 0
        startTimer()
    }

    /// Lays down whatever is left of the stroke being traced (when the trace ends or is cut short).
    private func finishInk() {
        let ink = traceInk
        traceInk = nil
        ink?(1)
    }

    private func tracePoint(_ e: Double) -> CGPoint {
        let total = traceLen.last ?? 0
        let want = CGFloat(e) * total
        var lo = 0, hi = traceLen.count - 1
        while hi - lo > 1 { let mid = (lo + hi) / 2; if traceLen[mid] < want { lo = mid } else { hi = mid } }
        let seg = max(traceLen[hi] - traceLen[lo], 0.0001)
        let f = (want - traceLen[lo]) / seg
        let a = tracePts[lo], b = tracePts[hi]
        return CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)
    }

    private func appear(at p: CGPoint) {
        hideWork?.cancel()
        position = p
        goal = p
        velocity = .zero   // a fresh pointer starts at rest, whatever it was doing when it last hid
        carry = .zero
        place()
        panel.alphaValue = 0
        if !Config.noOverlay { panel.orderFrontRegardless() }
        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; panel.animator().alphaValue = 1 }
        startTimer()
    }

    /// Glides to a point (global CoreGraphics coordinates, top-left origin).
    /// Seconds until the pointer finishes its current glide.
    var arrival: TimeInterval {
        let now = CACurrentMediaTime()
        return max(0, glideStart + glideTime - now, tracePts.isEmpty ? 0 : traceStart + traceTime - now)
    }

    func move(to cgPoint: CGPoint) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let target = CGPoint(x: cgPoint.x, y: primaryHeight - cgPoint.y)
        think(false)
        hideWork?.cancel()   // a new move means the agent is still here; an earlier reply's timer mustn't hide it
        if position != nil, tracePts.isEmpty, hypot(target.x - goal.x, target.y - goal.y) < 1 { return }
        tracePts = []
        finishInk()
        goal = target
        if position == nil {
            let m = NSEvent.mouseLocation
            var start = CGPoint(x: m.x + 40, y: m.y - 40)
            let dx = start.x - goal.x, dy = start.y - goal.y
            let dist = hypot(dx, dy)
            if dist > 450 {
                let scale = 220 / dist
                start = CGPoint(x: goal.x + dx * scale, y: goal.y + dy * scale)
            }
            appear(at: start)
            goal = target
        }
        beginGlide()
        startTimer()
    }

    /// Plans the glide to `goal` the way people move a mouse: a slight arc rather than a ruler line,
    /// a duration that grows with distance but less than in proportion (Fitts's law), and
    /// minimum-jerk timing, so it eases out of rest, travels, and settles without a bump.
    /// A pointer that is already moving keeps its speed into the new path (see `carry`).
    private func beginGlide() {
        guard let p = position else { return }
        let dx = goal.x - p.x, dy = goal.y - p.y
        let dist = hypot(dx, dy)
        let now = CACurrentMediaTime()
        let calm = reduceMotion
        var time: Double = dist < 2 ? 0 : min(0.85, max(0.24, 0.16 + 0.1 * log2(1 + dist / 18))) * Config.pointerGlide
        if calm { time *= 0.5 }   // Reduce Motion: get there quicker, with less travel to watch
        carry = .zero
        // Redirected while still moving (the display link ran a frame ago and measured a real speed):
        // leave at that speed, so there is no stop-start at the turn.
        if !calm, time > 0, hypot(velocity.x, velocity.y) > 60, link?.isPaused == false, now - lastTick < 0.1 {
            let ux = dx / dist, uy = dy / dist
            let forward = max(0, velocity.x * ux + velocity.y * uy)
            // Already heading for the goal: don't take longer than this speed needs, or the pointer
            // would run past and come back (2.5 x distance / speed is the longest time with no overshoot).
            if forward > 0 { time = min(time, max(0.12, Double(2.5 * dist / forward))) }
            // Speed that isn't toward the goal swings the path wide before it turns (about a fifth of
            // speed x time at most). Keep that swing under 120 pt, as a hand brakes hard to reverse.
            var sx = velocity.x - forward * ux, sy = velocity.y - forward * uy
            let side = hypot(sx, sy), most = CGFloat(120 / (0.1975 * time))
            if side > most { sx *= most / side; sy *= most / side }
            carry = CGPoint(x: forward * ux + sx, y: forward * uy + sy)
        }
        from = p
        glideStart = now
        glideTime = time
        // Bow the path a little to one side, as a wrist pivoting would; more on longer moves, capped.
        // Only from rest: a redirected glide already curves as it turns, and Reduce Motion goes straight.
        let bow = carry != .zero || calm ? 0 : min(dist * 0.12, 48) * (dx >= 0 ? 1 : -1)
        let nx = -dy / max(dist, 1), ny = dx / max(dist, 1)
        bend = CGPoint(x: p.x + dx / 2 + nx * bow, y: p.y + dy / 2 + ny * bow)
    }

    /// Runs `step` on every display refresh while something is moving, paused at rest.
    private func startTimer() {
        if let link { link.isPaused = false; return }
        guard let view = panel.contentView else { return }
        let l = view.displayLink(target: linkProxy, selector: #selector(LinkProxy.tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l
        lastTick = CACurrentMediaTime()
    }

    /// Waits until the pointer has glided to where it was sent (at most `limit` seconds).
    func arrive(limit: TimeInterval = 1.2) async {
        let end = Date().addingTimeInterval(limit * max(1, Config.pointerGlide))
        while Date() < end, let p = position, hypot(goal.x - p.x, goal.y - p.y) > 0.5 {
            try? await Task.sleep(nanoseconds: 16_000_000)
        }
    }

    /// A small press at the current spot: down quickly, then let go on a soft spring.
    func tap() {
        think(false)
        let rest: CGFloat = grabbing ? 0.86 : 1     // press from the size it has now, so a held pointer doesn't pop
        let down = rest * 0.88
        let press = CABasicAnimation(keyPath: "transform.scale")
        press.fromValue = rest
        press.toValue = down
        press.duration = 0.07
        press.timingFunction = CAMediaTimingFunction(name: .easeOut)
        press.fillMode = .forwards
        // Slightly under-damped: it comes back a touch past full size (under 2%) and settles.
        let release = CASpringAnimation(keyPath: "transform.scale")
        release.fromValue = down
        release.toValue = rest
        release.mass = 1
        release.stiffness = 420
        release.damping = 24
        release.beginTime = press.duration
        release.duration = release.settlingDuration
        let both = CAAnimationGroup()
        both.animations = [press, release]
        both.duration = press.duration + release.duration
        arrow.add(both, forKey: "tap")
    }

    func hide() {
        hideWork?.cancel()
        think(false)
        link?.invalidate()
        link = nil
        tracePts = []
        finishInk()
        avoidRects = []   // what it was keeping clear belongs to the job that just ended
        velocity = .zero
        carry = .zero
        guard position != nil else { return }
        position = nil
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; panel.animator().alphaValue = 0 },
                                             completionHandler: { [weak self] in MainActor.assumeIsolated {
                                                 guard let self, self.position == nil else { return }
                                                 self.panel.orderOut(nil)
                                                 self.card.isHidden = true
                                             } })
    }

    private func step() {
        guard var p = position else { return }
        let now = CACurrentMediaTime()
        let dt = max(1.0 / 240, min(1.0 / 20, now - lastTick))
        lastTick = now
        let cardMoving = easeCard(dt)
        var moving = p != goal || !tracePts.isEmpty
        if !tracePts.isEmpty {
            let u = traceTime <= 0 ? 1 : (now - traceStart) / traceTime
            let e = u >= 1 ? 1 : PenEase.value(u)
            let next = u >= 1 ? tracePts.last! : tracePoint(e)
            traceInk?(e)
            velocity = CGPoint(x: (next.x - p.x) / dt, y: (next.y - p.y) / dt)
            p = next
            if u >= 1 { tracePts = []; goal = p; finishInk() }
            position = p
            place()
        } else if moving {
            let u = glideTime <= 0 ? 1 : min(1, (now - glideStart) / glideTime)
            let e = u * u * u * (10 - 15 * u + 6 * u * u)         // minimum-jerk easing
            let k = 1 - e
            var next = u >= 1 ? goal : CGPoint(x: k * k * from.x + 2 * k * e * bend.x + e * e * goal.x,
                                                y: k * k * from.y + 2 * k * e * bend.y + e * e * goal.y)
            if u < 1, carry != .zero {
                // The minimum-jerk term for a start that is already moving: it leaves at the carried
                // speed and fades to nothing, with no speed or acceleration left, by the end.
                let u3: Double = u * u * u
                let h = CGFloat(glideTime * (u - u3 * (6 - 8 * u + 3 * u * u)))   // u - 6u³ + 8u⁴ - 3u⁵
                next.x += carry.x * h
                next.y += carry.y * h
            }
            velocity = CGPoint(x: (next.x - p.x) / dt, y: (next.y - p.y) / dt)
            p = next
            position = p
            place()
        } else {
            velocity = .zero
        }
        moving = moving || p != goal
        // A slight lean into horizontal travel, settling upright at rest. Never a spin.
        let target = max(-0.16, min(0.16, -velocity.x / 5000))
        let delta = target - angle
        let leaning = abs(delta) > 0.002
        if !moving && !leaning && !needsTransform && !cardMoving {
            link?.isPaused = true
            return
        }
        guard moving || leaning || needsTransform else { return }
        needsTransform = false
        angle += delta * CGFloat(1 - exp(-dt * 14))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arrow.setAffineTransform(CGAffineTransform(rotationAngle: angle).scaledBy(x: grabbing ? 0.86 : 1, y: grabbing ? 0.86 : 1))
        CATransaction.commit()
    }

    /// Springs the card toward its wanted size (critically damped: no wobble). True while still moving.
    private func easeCard(_ dt: Double) -> Bool {
        guard !card.isHidden, cardSize != cardTarget else { return false }
        let k: CGFloat = 520, c: CGFloat = 2 * sqrt(k)
        let t = CGFloat(dt)
        var w = cardSize.width, h = cardSize.height
        cardVel.width += (k * (cardTarget.width - w) - c * cardVel.width) * t
        cardVel.height += (k * (cardTarget.height - h) - c * cardVel.height) * t
        w += cardVel.width * t
        h += cardVel.height * t
        if abs(cardTarget.width - w) < 0.3, abs(cardTarget.height - h) < 0.3, abs(cardVel.width) + abs(cardVel.height) < 4 {
            w = cardTarget.width; h = cardTarget.height; cardVel = .zero
        }
        cardSize = CGSize(width: w, height: h)
        applyCard()
        return true
    }

    private func place() {
        guard let p = position else { return }
        // Keep the card on screen: put it on the left of the pointer near the right edge.
        let screen = NSScreen.screens.first { $0.frame.contains(p) } ?? NSScreen.main
        var left = (screen?.visibleFrame.maxX ?? .greatestFiniteMagnitude) - p.x < 300
        var above = p.y - (screen?.visibleFrame.minY ?? -.greatestFiniteMagnitude) < max(card.frame.height, 60) + 40
        // With places to keep clear, take the first side that is on screen and off all of them:
        // below-right, below-left, above-right, above-left. The side in use is tried first while the
        // card is showing, so it doesn't hop about as the pointer moves. None free: the edge rule above.
        if !avoidRects.isEmpty, let room = screen?.visibleFrame.insetBy(dx: 6, dy: 6) {
            // The larger of the size it has and the size it is easing to, so the answer holds as it grows.
            let s = CGSize(width: max(cardSize.width, cardTarget.width, 120), height: max(cardSize.height, cardTarget.height, 40))
            let free = { (l: Bool, a: Bool) -> Bool in
                let o = self.cardOrigin(left: l, above: a, size: s)
                let r = CGRect(x: p.x - self.tip.x + o.x, y: p.y - self.tip.y + o.y, width: s.width, height: s.height)
                return room.contains(r) && !self.avoidRects.contains { $0.intersects(r) }
            }
            var sides: [(Bool, Bool)] = [(false, false), (true, false), (false, true), (true, true)]
            if !card.isHidden { sides.insert((cardOnLeft, cardAbove), at: 0) }
            if let pick = sides.first(where: { free($0.0, $0.1) }) { left = pick.0; above = pick.1 }
        }
        if left != cardOnLeft || above != cardAbove {
            cardOnLeft = left
            cardAbove = above
            if !card.isHidden { applyCard() }
        }
        panel.setFrameOrigin(CGPoint(x: p.x - tip.x, y: p.y - tip.y))
    }
}

/// The pointer arrow used by Hands and its agents.
enum PointerShape {
    /// The Hands pointer: a compact, softly rounded arrowhead (tip, two wings and a shallow notch),
    /// smaller than the system pointer so it never hides what it points at. Top-left-origin points.
    static let outline: [CGPoint] = [(2, 2), (19.5, 8.2), (11.4, 11.4), (8.2, 19.5)].map { CGPoint(x: $0.0, y: $0.1) }
    /// Corner rounding per point: a fine tip, round wings, a soft notch.
    static let radii: [CGFloat] = [0.8, 2.4, 2.5, 2.4]
    /// The pointer's box; the outline's tip corner is at (2, 2) from its top-left.
    static let size = CGSize(width: 22, height: 22)
    /// Where the drawn tip actually is, from the top-left. Rounding pulls the apex back from the corner
    /// along the diagonal by radius x (1 / sin(half the tip angle) - 1) = 0.8 x 1.32 = 1.06 pt (the tip
    /// angle is 51 degrees), and the white outline puts half its 1.5 pt width back: 1.06 - 0.75 = 0.31 pt,
    /// which is 0.22 pt on each axis. Anchoring here makes the visible tip land on the target.
    static let apex = CGPoint(x: 2.22, y: 2.22)

    /// The outline as a path with rounded corners. `flipped` false gives bottom-left-origin layer coordinates.
    static func path(flipped: Bool, height: CGFloat? = nil) -> CGPath {
        let height = height ?? size.height
        let pts = outline.map { flipped ? $0 : CGPoint(x: $0.x, y: height - $0.y) }
        let path = CGMutablePath()
        let n = pts.count
        let mid = { (a: CGPoint, b: CGPoint) in CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
        path.move(to: mid(pts[n - 1], pts[0]))
        for i in 0..<n {
            path.addArc(tangent1End: pts[i], tangent2End: pts[(i + 1) % n], radius: radii[i])
        }
        path.closeSubpath()
        return path
    }

    /// Styled like the system pointer: solid fill, crisp white outline, soft shadow.
    static func style(_ shape: CAShapeLayer, color: NSColor, shadowDown: CGFloat) {
        shape.fillColor = color.cgColor
        shape.strokeColor = NSColor.white.cgColor
        shape.lineWidth = 1.5
        shape.lineJoin = .round
        shape.shadowColor = NSColor.black.cgColor
        shape.shadowOpacity = 0.3
        shape.shadowRadius = 2.5
        shape.shadowOffset = CGSize(width: 0, height: shadowDown)
    }

    static func layer(color: NSColor) -> CAShapeLayer {
        let shape = CAShapeLayer()
        shape.path = path(flipped: false)
        style(shape, color: color, shadowDown: -1.2)
        // Lean and press around the visible tip, which is also the point placed on the target.
        shape.anchorPoint = CGPoint(x: apex.x / size.width, y: (size.height - apex.y) / size.height)
        return shape
    }
}

/// Runs a step's actions as they stream in from the model (see ActionTap), one after another.
@MainActor
fileprivate final class EarlyRunner {
    private unowned let agent: Agent
    var ctx: ActionContext
    var notes: [String] = []
    var count = 0
    var failed = false

    init(agent: Agent, ctx: ActionContext) {
        self.agent = agent
        self.ctx = ctx
    }

    func run(_ feed: AsyncStream<Action>) async {
        for await action in feed {
            guard !failed, !Task.isCancelled else { continue }
            if count == 0 { agent.phase = .working }
            count += 1
            do {
                var current = ctx
                defer { ctx = current }
                notes.append(try await agent.runOne(action, current: &current))
            } catch let e as HandsError {
                notes.append("couldn't \(action.type): \(e.localizedDescription)")
                failed = true
            } catch {
                failed = true   // stopped
            }
        }
    }
}

/// Forwards display-link ticks to a Swift closure (CADisplayLink needs an Objective-C target).
final class LinkProxy: NSObject {
    private let fire: @MainActor () -> Void
    init(_ fire: @escaping @MainActor () -> Void) { self.fire = fire }
    @objc func tick(_ link: CADisplayLink) { MainActor.assumeIsolated { fire() } }
}
