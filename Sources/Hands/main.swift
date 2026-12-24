import AppKit
import ImageIO

// Developer test modes (run the binary from Terminal):
//   Hands --mcp               MCP server for Claude Code (forwards to the running app).
//   Hands --do "task"           Runs a task as if spoken.   Hands --panel   Opens the panel.
//   Hands --bubble "text"       Streams text into the bubble, for design checks.
//   Hands --capture-test        Captures the screen and lists accessibility items of the frontmost app.
//   Hands --serve               Only the tool server, for tests. Set HANDS_SUPPORT_DIR for it and its clients.
//   Hands --self-test           Checks the swipe and the user-is-back detection.
//   Hands --focus-test <user app id> <target app id>   Types as the user while another app is brought in front (scripts/focus-test.sh).
//   Hands --demo-overlay        Shows sample marks for 6 seconds.
//   Hands --record <dir> --apps "A,B"   Records only those apps and Hands' pointers, until <dir>/stop exists. --titles "A,B" keeps only windows whose title contains one of them.

let args = CommandLine.arguments

func argValue(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

@MainActor
func runOverlayThenExit(_ marks: [ResolvedMark], seconds: TimeInterval = 6) {
    let overlay = OverlayController()
    overlay.show(marks)
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { exit(0) }
}

if let dir = argValue("--record") {
    EvidenceRecorder.run(dir: dir, fps: argValue("--fps").flatMap(Double.init) ?? 12,
                         apps: (argValue("--apps") ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) },
                         desktop: args.contains("--desktop"),
                         titles: (argValue("--titles") ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
}

if let dir = argValue("--marks") {
    // Developer: write each known agent's badge mark to <dir>/<name>.png, on white for checking (--clear: transparent, --size N: pixels).
    if let n = argValue("--size").flatMap(Int.init), n > 96 { AgentIdentity.markSide = n }
    MainActor.assumeIsolated {
        for client in ["claude-code", "codex-mcp-client", "antigravity", "gemini-cli", "grok", "muse", "cursor"] {
            let id = AgentIdentity.resolve(client: client, hostApp: nil)
            let n = CGFloat(argValue("--size").flatMap(Double.init) ?? 96)
            let img = NSImage(size: NSSize(width: n, height: n))
            img.lockFocus()
            if !args.contains("--clear") { NSColor.white.setFill(); NSRect(x: 0, y: 0, width: n, height: n).fill() }
            id.mark.draw(in: NSRect(x: n / 6, y: n / 6, width: n * 2 / 3, height: n * 2 / 3))
            img.unlockFocus()
            if let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(id.name).png"))
            }
        }
    }
    exit(0)
} else if let wid = argValue("--ax-dump").flatMap(UInt32.init), let w = Windows.find(wid) {
    // Developer: print the raw accessibility tree of one window (role/subrole, settable value, frame, name).
    let app = AXUIElementCreateApplication(w.pid)
    AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    usleep(500_000)
    var queue: [(AXUIElement, Int)] = AXSnapshot.axWindow(pid: w.pid, windowID: wid).map { [($0, 0)] } ?? []
    var n = 0
    while !queue.isEmpty && n < 4000 {
        let (el, d) = queue.removeFirst(); n += 1
        let role = AXSnapshot.string(el, kAXRoleAttribute as String) ?? "?"
        let sub = AXSnapshot.string(el, kAXSubroleAttribute as String) ?? ""
        let name = (AXSnapshot.string(el, kAXDescriptionAttribute as String) ?? AXSnapshot.string(el, kAXTitleAttribute as String) ?? AXSnapshot.string(el, "AXPlaceholderValue") ?? "").prefix(50)
        var settable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable)
        let f = AXSnapshot.windowFrameOf(el).map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width)),\(Int($0.height))" } ?? "-"
        if args.contains("--all") || role.contains("Text") || settable.boolValue || sub.contains("Text") {
            print(String(repeating: " ", count: min(d, 30)) + "\(role) \(sub) \(settable.boolValue ? "[value settable]" : "") \"\(name)\" [\(f)]")
        }
        queue += AXSnapshot.elements(el, kAXChildrenAttribute as String).map { ($0, d + 1) }
    }
    print("nodes:", n)
    exit(0)
} else if args.contains("--self-test") {
    exit(UserInput.selfTest() ? 0 : 1)
} else if args.contains("--gate-test") {
    exit(MainActor.assumeIsolated { FocusTest.gate() } ? 0 : 1)
} else if let user = argValue("--hold-test") {
    NSApplication.shared.setActivationPolicy(.accessory)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        // Swift 6.3 can't type a closure that only calls exit(), so exit outside it.
        let passed = MainActor.assumeIsolated { FocusTest.hold(user: user) }
        exit(passed ? 0 : 1)
    }
    NSApplication.shared.run()
} else if let times = argValue("--focus-stress").flatMap({ Int($0) }), args.count >= 2 {
    let (user, target) = (args[args.count - 2], args[args.count - 1])
    NSApplication.shared.setActivationPolicy(.accessory)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        let passed = MainActor.assumeIsolated { FocusTest.stress(user: user, target: target, times: times) }
        exit(passed ? 0 : 1)
    }
    NSApplication.shared.run()
} else if let user = argValue("--focus-test"), let target = args.last {
    NSApplication.shared.setActivationPolicy(.accessory)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        // Swift 6.3 can't type a closure that only calls exit(), so exit outside it.
        let passed = MainActor.assumeIsolated { FocusTest.run(user: user, target: target) }
        exit(passed ? 0 : 1)
    }
    NSApplication.shared.run()
} else if args.contains("--serve") {
    guard ProcessInfo.processInfo.environment["HANDS_SUPPORT_DIR"]?.isEmpty == false else { print("Set HANDS_SUPPORT_DIR first."); exit(1) }
    NSApplication.shared.setActivationPolicy(.accessory)
    let server = MainActor.assumeIsolated {
        let host = ToolHost(hud: Buddy(), speaker: Speaker())
        return ControlServer { await host.handle($0) }
    }
    server.start()
    withExtendedLifetime(server) { NSApplication.shared.run() }
} else if args.contains("--mcp") {
    MCPBridge.run()
} else if args.count > 1 && (args[1] == "--cli" || CLIBridge.subcommands.contains(args[1])) {
    CLIBridge.run(Array(args.dropFirst()))
} else if args.count == 1 && URL(fileURLWithPath: args[0]).lastPathComponent == "hands" {
    CLIBridge.run(["help"])
} else if args.contains("--capture-test") {
    NSApplication.shared.setActivationPolicy(.accessory)
    Task { @MainActor in
        do {
            let shot = try await ScreenGrabber.capture()
            print("shot: \(shot.url.path) \(Int(shot.pixelSize.width))x\(Int(shot.pixelSize.height)) bounds: \(shot.bounds)")
            let app = NSWorkspace.shared.frontmostApplication
            let items = app.map { AXSnapshot.collect(pid: $0.processIdentifier, within: shot.bounds) } ?? []
            for w in Windows.all().prefix(20) { print("window \(w.id) \(w.app) \"\(w.title)\" onScreen=\(w.onScreen) \(w.frame)") }
            if let off = Windows.all().first(where: { !$0.onScreen }) {
                let ws = try await ScreenGrabber.capture(window: off.id)
                print("other-desktop window \(off.app) captured: \(ws.url.path) \(ws.pixelSize)")
            }
            print("frontmost: \(app?.localizedName ?? "?") ax-trusted: \(AXSnapshot.trusted) items: \(items.count)")
            for i in items.prefix(15) { print("  \(i.id) \(i.role) \"\(i.title)\" \(shot.rectToImage(i.frame).integral)") }
            exit(0)
        } catch {
            print("error: \(error.localizedDescription)")
            exit(1)
        }
    }
    NSApplication.shared.run()
} else if args.contains("--demo-overlay") {
    NSApplication.shared.setActivationPolicy(.accessory)
    let b = CGDisplayBounds(CGMainDisplayID())
    let marks = [
        ResolvedMark(kind: .ring, rect: CGRect(x: b.midX, y: b.midY, width: 0, height: 0), label: "Click here"),
        ResolvedMark(kind: .box, rect: CGRect(x: b.minX + 80, y: b.minY + 120, width: 260, height: 90), label: "This panel"),
        ResolvedMark(kind: .circle, rect: CGRect(x: b.midX - 320, y: b.midY - 40, width: 180, height: 60), label: nil),
        ResolvedMark(kind: .underline, rect: CGRect(x: b.midX + 180, y: b.midY + 120, width: 200, height: 24), label: nil),
        ResolvedMark(kind: .arrow, rect: CGRect(x: b.midX - 200, y: b.midY + 220, width: 0, height: 0), end: CGPoint(x: b.midX - 20, y: b.midY + 30), label: "Here"),
    ]
    Task { @MainActor in runOverlayThenExit(marks) }
    NSApplication.shared.run()
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let controller = MainActor.assumeIsolated { AppController() }
    app.delegate = controller
    app.run()
}
