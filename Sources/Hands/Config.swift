import Foundation
import Security

enum HandsError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

enum AssistantBackend: String, CaseIterable {
    case claude
    case agy
    case codex
    case gemini
    case customAPI

    var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .agy: return "Antigravity"
        case .codex: return "Codex"
        case .gemini: return "Gemini"
        case .customAPI: return "Custom API"
        }
    }
}

struct ModelPreset {
    let backend: AssistantBackend
    let model: String
    let label: String
}

enum Config {
    private static let d = UserDefaults.standard

    static let claudePresets: [ModelPreset] = [
        ModelPreset(backend: .claude, model: "sonnet", label: "Sonnet · fast"),
        ModelPreset(backend: .claude, model: "opus", label: "Opus · smartest"),
        ModelPreset(backend: .claude, model: "haiku", label: "Haiku · fastest"),
    ]

    static let fallbackAgyPresets: [ModelPreset] = [
        ModelPreset(backend: .agy, model: "gemini-4-neon-xhigh", label: "Gemini 4 Neon (XHigh)"),
        ModelPreset(backend: .agy, model: "gemini-4-neon-high", label: "Gemini 4 Neon (High)"),
        ModelPreset(backend: .agy, model: "gemini-4-neon-medium", label: "Gemini 4 Neon (Medium)"),
        ModelPreset(backend: .agy, model: "gemini-4-neon-low", label: "Gemini 4 Neon (Low)"),
        ModelPreset(backend: .agy, model: "gemini-4-carbon-high", label: "Gemini 4 Carbon (High)"),
        ModelPreset(backend: .agy, model: "gemini-4-carbon-medium", label: "Gemini 4 Carbon (Medium)"),
        ModelPreset(backend: .agy, model: "gemini-4-carbon-low", label: "Gemini 4 Carbon (Low)"),
        ModelPreset(backend: .agy, model: "gemini-4-hydrogen-xhigh", label: "Gemini 4 Hydrogen (XHigh)"),
        ModelPreset(backend: .agy, model: "gemini-4-hydrogen-high", label: "Gemini 4 Hydrogen (High)"),
        ModelPreset(backend: .agy, model: "gemini-4-hydrogen-medium", label: "Gemini 4 Hydrogen (Medium)"),
        ModelPreset(backend: .agy, model: "gemini-4-hydrogen-low", label: "Gemini 4 Hydrogen (Low)"),
    ]

    nonisolated(unsafe) private static var cachedAgyPresets: [ModelPreset]?

    /// Live Antigravity models fetched from `agy models` in the background (falls back to built-in list until ready).
    static var agyPresets: [ModelPreset] {
        cachedAgyPresets ?? fallbackAgyPresets
    }

    static func refreshAgyModels() {
        guard let agy = executablePath(named: "agy") else { return }
        DispatchQueue.global(qos: .utility).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: agy)
            p.arguments = ["models"]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                guard p.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return }
                var parsed: [ModelPreset] = []
                for rawLine in text.split(separator: "\n") {
                    // Strip carriage returns / spinner output before the real model line.
                    let line = rawLine.split(separator: "\r").last.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
                    guard !line.isEmpty, !line.hasPrefix("Fetching") else { continue }
                    let parts = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
                    guard let slug = parts.first.map(String.init), !slug.isEmpty else { continue }
                    let label = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : slug
                    parsed.append(ModelPreset(backend: .agy, model: slug, label: label))
                }
                if !parsed.isEmpty { cachedAgyPresets = parsed }
            } catch {}
        }
    }

    /// Live Codex models read from `~/.codex/config.toml` and `~/.codex/models_cache.json`.
    static var codexPresets: [ModelPreset] {
        var out: [ModelPreset] = [ModelPreset(backend: .codex, model: "", label: "Default (Codex picks)")]
        var seen: Set<String> = [""]
        let home = NSHomeDirectory()
        // Include the configured default model explicitly if present in ~/.codex/config.toml.
        if let toml = try? String(contentsOfFile: "\(home)/.codex/config.toml", encoding: .utf8) {
            for line in toml.split(separator: "\n") {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("model"), let eq = t.firstIndex(of: "=") {
                    let key = t[..<eq].trimmingCharacters(in: .whitespaces)
                    if key == "model" {
                        let slug = t[t.index(after: eq)...].trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                        if !slug.isEmpty, seen.insert(slug).inserted {
                            out.append(ModelPreset(backend: .codex, model: slug, label: slug))
                        }
                        break
                    }
                }
            }
        }
        if let data = try? Data(contentsOf: URL(fileURLWithPath: "\(home)/.codex/models_cache.json")),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let models = obj["models"] as? [[String: Any]] {
            for m in models {
                let vis = m["visibility"] as? String ?? "list"
                guard vis == "list", let slug = m["slug"] as? String, !slug.isEmpty, seen.insert(slug).inserted else { continue }
                let label = (m["display_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? slug
                out.append(ModelPreset(backend: .codex, model: slug, label: label))
            }
        }
        return out
    }

    static let geminiPresets: [ModelPreset] = [
        ModelPreset(backend: .gemini, model: "", label: "Default"),
    ]

    static func presets(for backend: AssistantBackend) -> [ModelPreset] {
        switch backend {
        case .claude: return claudePresets
        case .agy: return agyPresets
        case .codex: return codexPresets
        case .gemini: return geminiPresets
        case .customAPI: return []
        }
    }

    static var backend: AssistantBackend {
        get { AssistantBackend(rawValue: d.string(forKey: "backend") ?? "claude") ?? .claude }
        set { d.set(newValue.rawValue, forKey: "backend") }
    }

    /// Model alias/id passed to the active backend. Sonnet by default for speed.
    static var model: String {
        get { d.string(forKey: "model") ?? "sonnet" }
        set { d.set(newValue, forKey: "model") }
    }

    static var customBaseURL: String {
        get { d.string(forKey: "customBaseURL") ?? "http://127.0.0.1:11434/v1/chat/completions" }
        set { d.set(newValue, forKey: "customBaseURL") }
    }

    static var customModel: String {
        get { d.string(forKey: "customModel") ?? "llama3.2-vision" }
        set { d.set(newValue, forKey: "customModel") }
    }

    /// Kept in the login Keychain, never in preferences. A key saved by an older build is moved over on first read.
    static var customAPIKey: String {
        get {
            if let legacy = d.string(forKey: "customAPIKey") {
                d.removeObject(forKey: "customAPIKey")
                if !legacy.isEmpty { Keychain.set(legacy, account: "customAPIKey") }
                return legacy
            }
            return Keychain.get(account: "customAPIKey") ?? ""
        }
        set { Keychain.set(newValue, account: "customAPIKey") }
    }

    static var speakReplies: Bool {
        get { d.object(forKey: "speakReplies") as? Bool ?? true }
        set { d.set(newValue, forKey: "speakReplies") }
    }

    /// Keep a live video feed of the windows agents work in (instant looks), instead of a fresh capture each time.
    static var liveFeed: Bool {
        get { d.object(forKey: "liveFeed") as? Bool ?? true }
        set { d.set(newValue, forKey: "liveFeed") }
    }

    /// Whether Hands may click and type, or only point.
    static var allowActions: Bool {
        get { d.object(forKey: "allowActions") as? Bool ?? true }
        set { d.set(newValue, forKey: "allowActions") }
    }

    /// Lets agents type and press keys in a window that isn't its app's active one, by making that window the
    /// app's key window without raising it, activating the app or switching desktops. It uses a private
    /// window-server call that can change between macOS versions, so it is off unless switched on:
    /// `defaults write com.andrewdo.hands backgroundKeyWindow -bool true`. Off, Hands refuses as before.
    static var backgroundKeyWindow: Bool {
        get { d.object(forKey: "backgroundKeyWindow") as? Bool ?? false }
        set { d.set(newValue, forKey: "backgroundKeyWindow") }
    }

    /// Most act-then-look rounds for one request, so a confused run can't go on forever.
    static let maxActSteps = 8

    /// Plan the first step from the words so far while the user is still talking (every assistant).
    static var planWhileTalking: Bool {
        get { d.object(forKey: "planWhileTalking") as? Bool ?? true }
        set { d.set(newValue, forKey: "planWhileTalking") }
    }

    /// The user's own standing instructions for Hands, added to every agent's system prompt.
    static var customInstructions: String {
        get { d.string(forKey: "customInstructions") ?? "" }
        set { d.set(newValue, forKey: "customInstructions") }
    }

    /// How long agent pointers take to glide: 1 is normal, more is slower (easier to follow along).
    static var pointerGlide: Double {
        get { d.object(forKey: "pointerGlide") as? Double ?? 1.0 }
        set { d.set(newValue, forKey: "pointerGlide") }
    }

    /// Seconds a send or delete waits on screen, stoppable with Esc, before it happens.
    static let countdownSeconds = 3

    /// Follow-up questions within this window continue the same conversation.
    static let followUpWindow: TimeInterval = 180

    /// How long marks stay on screen after the reply finishes.
    static let marksLinger: TimeInterval = 10

    static func executablePath(named name: String, overrideKey: String? = nil, extraCandidates: [String] = []) -> String? {
        if let overrideKey, let p = d.string(forKey: overrideKey), FileManager.default.isExecutableFile(atPath: p) { return p }
        let home = NSHomeDirectory()
        // Standard install locations first; legacy locations (like ~/.claude/local) only as a last resort,
        // since an old wrapper can linger there after its install is gone.
        let candidates = [
            "\(home)/.local/bin/\(name)",
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)",
        ] + extraCandidates
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) && !isBrokenWrapper($0) }
    }

    /// A small shell script that execs a file which no longer exists.
    private static func isBrokenWrapper(_ path: String) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path), (attrs[.size] as? Int ?? 0) < 4096,
              let text = try? String(contentsOfFile: path, encoding: .utf8), text.hasPrefix("#!") else { return false }
        for line in text.split(separator: "\n") where line.contains("exec ") {
            let words = line.split(separator: " ").map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
            if let target = words.first(where: { $0.hasPrefix("/") }), !FileManager.default.fileExists(atPath: target) { return true }
        }
        return false
    }

    static func isBackendAvailable(_ backend: AssistantBackend) -> Bool {
        switch backend {
        case .claude: return executablePath(named: "claude", overrideKey: "claudePath", extraCandidates: ["\(NSHomeDirectory())/.claude/local/claude"]) != nil
        case .agy: return executablePath(named: "agy") != nil
        case .codex: return executablePath(named: "codex") != nil
        case .gemini: return executablePath(named: "gemini") != nil
        case .customAPI: return !customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    static var claudePath: String {
        executablePath(named: "claude", overrideKey: "claudePath", extraCandidates: ["\(NSHomeDirectory())/.claude/local/claude"]) ?? "claude"
    }

    /// `HANDS_NO_OVERLAY=1` keeps every pointer, caption, mark and glow off screen (for benchmarks and tests
    /// that run while someone is using the Mac). Only the drawing is skipped: timing and actions are the same.
    static let noOverlay = ProcessInfo.processInfo.environment["HANDS_NO_OVERLAY"] == "1"

    /// Working directory for headless assistant runs; screenshots live under it.
    static var supportDir: URL {
        // A test server (`Hands --serve`) and its clients keep their socket and files apart from the real app's.
        if let dir = ProcessInfo.processInfo.environment["HANDS_SUPPORT_DIR"], !dir.isEmpty {
            let u = URL(fileURLWithPath: dir, isDirectory: true)
            try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
            return u
        }
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hands", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    static var shotsDir: URL {
        let u = supportDir.appendingPathComponent("shots", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
}

/// Generic-password items for Hands in the login Keychain.
enum Keychain {
    private static let service = "Hands"

    static func get(account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String, account: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        SecItemAdd(add as CFDictionary, nil)
    }
}
