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

    static let presets: [ModelPreset] = [
        ModelPreset(backend: .claude, model: "sonnet", label: "Claude · Sonnet"),
        ModelPreset(backend: .claude, model: "opus", label: "Claude · Opus"),
        ModelPreset(backend: .claude, model: "haiku", label: "Claude · Haiku"),
        ModelPreset(backend: .agy, model: "gemini-4-hydrogen-high", label: "Antigravity · Gemini 4 Hydrogen (High)"),
        ModelPreset(backend: .agy, model: "gemini-4-hydrogen-medium", label: "Antigravity · Gemini 4 Hydrogen (Medium)"),
        ModelPreset(backend: .agy, model: "gemini-4-hydrogen-low", label: "Antigravity · Gemini 4 Hydrogen (Low)"),
        ModelPreset(backend: .codex, model: "", label: "Codex · Default"),
        ModelPreset(backend: .gemini, model: "", label: "Gemini · Default"),
    ]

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

    /// Whether Hands may click and type, or only point.
    static var allowActions: Bool {
        get { d.object(forKey: "allowActions") as? Bool ?? true }
        set { d.set(newValue, forKey: "allowActions") }
    }

    /// Most act-then-look rounds for one request, so a confused run can't go on forever.
    static let maxActSteps = 8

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

    /// Working directory for headless assistant runs; screenshots live under it.
    static var supportDir: URL {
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
