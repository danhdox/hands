import Foundation

enum HandsError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

enum Config {
    private static let d = UserDefaults.standard

    /// Model alias passed to `claude --model`. Sonnet by default for speed.
    static var model: String {
        get { d.string(forKey: "model") ?? "sonnet" }
        set { d.set(newValue, forKey: "model") }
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

    /// Follow-up questions within this window continue the same Claude conversation.
    static let followUpWindow: TimeInterval = 180

    /// How long marks stay on screen after the reply finishes.
    static let marksLinger: TimeInterval = 10

    static var claudePath: String {
        if let p = d.string(forKey: "claudePath"), FileManager.default.isExecutableFile(atPath: p) { return p }
        let home = NSHomeDirectory()
        let candidates = [
            "\(home)/.local/bin/claude",
            "\(home)/.claude/local/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "claude"
    }

    /// Working directory for the headless Claude runs; screenshots live under it.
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
