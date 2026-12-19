import AppKit

/// Opens an app by name for `open_app`, without bringing it forward. Tries the usual folders first
/// (ActionRunner.openApp), then apps kept in a subfolder ("/Applications/DaVinci Resolve/DaVinci
/// Resolve.app"), then Spotlight, so agents can open every app the user has, not just top-level ones.
enum AppLocator {
    @MainActor static func open(named raw: String) async throws -> NSRunningApplication {
        let name = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ".app", with: "")
        do { return try await ActionRunner.openApp(named: name) } catch {
            guard let url = find(name) else { throw error }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            return try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        }
    }

    static func find(_ name: String) -> URL? {
        let fm = FileManager.default
        let want = name.lowercased()
        // One folder down in the app folders.
        for dir in ["/Applications", "\(NSHomeDirectory())/Applications"] {
            for sub in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where !sub.hasSuffix(".app") {
                let folder = URL(fileURLWithPath: dir).appendingPathComponent(sub)
                for item in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where item.hasSuffix(".app") {
                    if item.dropLast(4).lowercased() == want { return folder.appendingPathComponent(item) }
                }
            }
        }
        // Spotlight, by the name people see ("Resolve" also finds "DaVinci Resolve").
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        let safe = name.replacingOccurrences(of: "\"", with: "")
        p.arguments = ["kMDItemContentType == 'com.apple.application-bundle' && kMDItemDisplayName == '*\(safe)*'cd"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        let paths = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").map(String.init)
            .filter { $0.hasPrefix("/Applications") || $0.hasPrefix("/System/Applications") || $0.hasPrefix(NSHomeDirectory() + "/Applications") }
        // The closest name wins: exact, then shortest containing it.
        let best = paths.min { a, b in
            let na = URL(fileURLWithPath: a).deletingPathExtension().lastPathComponent.lowercased()
            let nb = URL(fileURLWithPath: b).deletingPathExtension().lastPathComponent.lowercased()
            return (na == want ? 0 : na.count) < (nb == want ? 0 : nb.count)
        }
        return best.map { URL(fileURLWithPath: $0) }
    }
}
