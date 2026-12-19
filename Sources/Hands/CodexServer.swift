import Foundation

/// Codex kept running for a whole task: `codex app-server` (JSON-RPC over stdin/stdout) with one
/// thread per agent. Each step is one turn with the screenshot attached as a local image and Hands'
/// reply schema as the turn's output schema, so there's no process start, sign-in check or MCP
/// start-up per step (about 2 s a step instead of 10+ with `codex exec`).
///
/// It runs with its own CODEX_HOME (in Hands' support folder, signed in through a link to
/// ~/.codex/auth.json), so the user's MCP servers, plugins, hooks and memories don't load for it.
final class CodexServer: @unchecked Sendable {
    private let proc = Process()
    private let input = Pipe()
    private let lock = NSLock()
    private var nextID = 0
    private var responses: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var turnWaiter: CheckedContinuation<String, Error>?
    private var turnText = ""
    private var turnError: String?
    private var turnID: String?
    private var tap: ActionTap?               // gets the reply's text as Codex writes it
    private var dropped: Set<String> = []     // turns stopped by a change of course; their late events are ignored
    private var turnSerial = 0
    private(set) var threadID: String?
    private var errTail: [String] = []
    private var closed = false
    private var idle: DispatchWorkItem?

    init(executable: String, model: String, env: [String: String]) {
        signal(SIGPIPE, SIG_IGN)
        var env = env
        env["CODEX_HOME"] = CodexServer.home().path
        var args = ["app-server"]
        for feature in ["apps", "plugins", "hooks", "memories", "multi_agent", "goals", "computer_use", "browser_use", "in_app_browser"] {
            args += ["--disable", feature]
        }
        if !model.isEmpty, model != "default" { args += ["-c", "model=\"\(model)\""] }
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.environment = env
        proc.currentDirectoryURL = Config.supportDir
        let out = Pipe(), err = Pipe()
        proc.standardInput = input
        proc.standardOutput = out
        proc.standardError = err
        proc.terminationHandler = { [weak self] _ in self?.failAll("Stopped.") }
        do { try proc.run() } catch { closed = true; return }
        armIdle()
        Thread.detachNewThread { [weak self] in
            var pending = Data()
            let h = out.fileHandleForReading
            while true {
                let chunk = h.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                while let nl = pending.firstIndex(of: 0x0A) {
                    let line = pending[pending.startIndex..<nl]
                    pending.removeSubrange(pending.startIndex...nl)
                    if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { self?.receive(obj) }
                }
            }
        }
        Thread.detachNewThread { [weak self] in
            let h = err.fileHandleForReading
            while true {
                let chunk = h.availableData
                if chunk.isEmpty { break }
                let text = String(decoding: chunk, as: UTF8.self)
                self?.lock.withLock { self?.errTail = Array(((self?.errTail ?? []) + text.split(separator: "\n").map(String.init)).suffix(4)) }
            }
        }
    }

    /// Hands' own Codex home: a minimal config, signed in through a link to the user's Codex sign-in.
    static func home() -> URL {
        let dir = Config.supportDir.appendingPathComponent("codex-home", isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let auth = dir.appendingPathComponent("auth.json")
        let real = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codex/auth.json")
        if (try? fm.destinationOfSymbolicLink(atPath: auth.path)) == nil, fm.fileExists(atPath: real.path) {
            try? fm.removeItem(at: auth)
            try? fm.createSymbolicLink(at: auth, withDestinationURL: real)
        }
        // Medium, not low: at low, Codex clicked neighbouring buttons (4 or 7 for 5) and needed twice the rounds.
        let config = dir.appendingPathComponent("config.toml")
        let settings = "# Hands' own Codex settings (no MCP servers, plugins or hooks).\nmodel_reasoning_effort = \"medium\"\n"
        // Hands' earlier default, with nothing else changed by the user: move it up to medium.
        let lines = (try? String(contentsOf: config, encoding: .utf8))?.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        if lines == nil || lines == ["model_reasoning_effort = \"low\""] {
            try? settings.write(to: config, atomically: true, encoding: .utf8)
        }
        return dir
    }

    var isRunning: Bool { lock.withLock { !closed } && proc.isRunning }
    func stderrTail() -> String { lock.withLock { errTail.joined(separator: " ") } }

    /// Starts the conversation (or picks up an earlier one after a restart).
    func open(instructions: String, resume: String?) async throws {
        if lock.withLock({ threadID }) != nil { return }
        _ = try await request("initialize", ["clientInfo": ["name": "hands", "version": "0.2"]])
        notify("initialized", [:])
        if let resume {
            if let r = try? await request("thread/resume", ["threadId": resume]),
               let id = (r["thread"] as? [String: Any])?["id"] as? String {
                lock.withLock { threadID = id }
                return
            }
        }
        let r = try await request("thread/start", ["sandbox": "read-only", "approvalPolicy": "never",
                                                    "developerInstructions": instructions, "cwd": Config.supportDir.path])
        guard let id = (r["thread"] as? [String: Any])?["id"] as? String else { throw HandsError.message("Codex didn't start a conversation.") }
        lock.withLock { threadID = id }
    }

    /// One step: the prompt and screenshot in, the final message out.
    func turn(text: String, image: URL?, schemaJSON: String, tap: ActionTap? = nil, timeout: TimeInterval = 120) async throws -> String {
        guard let thread = lock.withLock({ threadID }) else { throw HandsError.message("Codex isn't ready.") }
        var items: [[String: Any]] = []
        if let image { items.append(["type": "localImage", "path": image.path]) }
        items.append(["type": "text", "text": text])
        let serial = lock.withLock { () -> Int in idle?.cancel(); turnText = ""; turnError = nil; turnID = nil; self.tap = tap; turnSerial += 1; return turnSerial }
        return try await withCheckedThrowingContinuation { c in
            lock.withLock { turnWaiter = c }
            Task { [weak self] in
                do {
                    let r = try await self?.request("turn/start", ["threadId": thread, "input": items, "outputSchema": CodexServer.rawMarker],
                                                     raw: schemaJSON)
                    guard let self, let id = (r?["turn"] as? [String: Any])?["id"] as? String else { return }
                    // Interrupted before Codex said which turn it was: stop that turn now.
                    let stale = self.lock.withLock { () -> Bool in
                        if self.turnSerial == serial, self.turnWaiter != nil { self.turnID = id; return false }
                        self.dropped.insert(id)
                        return true
                    }
                    if stale { self.notifyRequest("turn/interrupt", ["threadId": thread, "turnId": id]) }
                } catch { self?.finishTurn(error: error) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, self.lock.withLock({ self.turnWaiter != nil }) else { return }
                self.interrupt()
            }
        }
    }

    /// Stops the step in flight but keeps Codex and the conversation, for a change of course.
    func interrupt() {
        let (thread, turn) = lock.withLock { () -> (String?, String?) in
            if let t = turnID { dropped.insert(t) }
            return (threadID, turnID)
        }
        if let thread, let turn { notifyRequest("turn/interrupt", ["threadId": thread, "turnId": turn]) }
        finishTurn(error: HandsError.message("Stopped."))
    }

    func close() {
        lock.withLock { idle?.cancel(); idle = nil }
        try? input.fileHandleForWriting.close()
        if proc.isRunning { proc.terminate() }
        failAll("Stopped.")
    }

    // MARK: JSON-RPC

    /// Stands in for JSON text that must go out with its key order kept (the output schema).
    static let rawMarker = "__hands_raw_json__"

    private func request(_ method: String, _ params: [String: Any], raw: String? = nil) async throws -> [String: Any] {
        guard isRunning else { throw HandsError.message("Couldn't start Codex (\(stderrTail().prefix(160))).") }
        return try await withCheckedThrowingContinuation { c in
            let id = lock.withLock { () -> Int in nextID += 1; responses[nextID] = c; return nextID }
            write(["id": id, "method": method, "params": params], raw: raw)
        }
    }

    private func notify(_ method: String, _ params: [String: Any]) { write(["method": method, "params": params]) }

    /// A request whose answer nobody waits for.
    private func notifyRequest(_ method: String, _ params: [String: Any]) {
        let id = lock.withLock { () -> Int in nextID += 1; return nextID }
        write(["id": id, "method": method, "params": params])
    }

    private func write(_ obj: [String: Any], raw: String? = nil) {
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        if let raw {
            data = Data(String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "\"\(CodexServer.rawMarker)\"", with: raw).utf8)
        }
        do { try input.fileHandleForWriting.write(contentsOf: data + Data([0x0A])) } catch { failAll("Stopped.") }
    }

    private func receive(_ o: [String: Any]) {
        if let id = (o["id"] as? NSNumber)?.intValue, o["method"] == nil {
            let c = lock.withLock { responses.removeValue(forKey: id) }
            if let err = o["error"] as? [String: Any] {
                c?.resume(throwing: HandsError.message("Codex: \(err["message"] as? String ?? "error")"))
            } else {
                c?.resume(returning: o["result"] as? [String: Any] ?? [:])
            }
            return
        }
        guard let method = o["method"] as? String, let params = o["params"] as? [String: Any] else { return }
        // Codex asking for approval of something: Hands never lets it run commands or edit files.
        if let id = o["id"] {
            write(["id": id, "result": ["decision": "denied"]])
            return
        }
        // Events of a turn that was stopped for a change of course belong to nobody.
        let eventTurn = (params["turnId"] as? String) ?? ((params["turn"] as? [String: Any])?["id"] as? String)
        if let t = eventTurn {
            let skip = lock.withLock { () -> Bool in
                if dropped.contains(t) { if method == "turn/completed" { dropped.remove(t) }; return true }
                return turnID != nil && turnID != t
            }
            if skip { return }
        }
        switch method {
        case "item/agentMessage/delta":
            if let piece = params["delta"] as? String { lock.withLock { tap }?.feed(text: piece) }
        case "item/started":
            if let item = params["item"] as? [String: Any], item["type"] as? String == "agentMessage" { lock.withLock { tap }?.restart() }
        case "item/completed":
            if let item = params["item"] as? [String: Any], item["type"] as? String == "agentMessage" {
                lock.withLock { turnText = item["text"] as? String ?? turnText }
            }
        case "error":
            let msg = (params["error"] as? [String: Any])?["message"] as? String
            if params["willRetry"] as? Bool != true { lock.withLock { turnError = msg ?? "Codex hit an error." } }
        case "turn/completed":
            let (text, err) = lock.withLock { (turnText, turnError) }
            if text.isEmpty, let err { finishTurn(error: HandsError.message(err)) } else { finishTurn(text: text) }
        default: break
        }
    }

    private func finishTurn(text: String = "", error: Error? = nil) {
        let w = lock.withLock { () -> CheckedContinuation<String, Error>? in
            defer { turnWaiter = nil; turnID = nil; tap = nil }
            return turnWaiter
        }
        armIdle()
        if let error { w?.resume(throwing: error) } else { w?.resume(returning: text) }
    }

    /// Nobody needs it after a few idle minutes; the conversation resumes from disk if they do.
    private func armIdle() {
        let item = DispatchWorkItem { [weak self] in self?.close() }
        lock.withLock { idle?.cancel(); idle = item }
        DispatchQueue.global().asyncAfter(deadline: .now() + 180, execute: item)
    }

    private func failAll(_ message: String) {
        let (rs, w) = lock.withLock { () -> ([CheckedContinuation<[String: Any], Error>], CheckedContinuation<String, Error>?) in
            closed = true
            defer { responses = [:]; turnWaiter = nil }
            return (Array(responses.values), turnWaiter)
        }
        rs.forEach { $0.resume(throwing: HandsError.message(message)) }
        w?.resume(throwing: HandsError.message(message))
    }
}
