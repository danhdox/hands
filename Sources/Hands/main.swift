import AppKit
import ImageIO

// Developer test modes (run the binary from Terminal):
//   Hands --mcp               MCP server for Claude Code (forwards to the running app).
//   Hands --do "task"           Runs a task as if spoken.   Hands --panel   Opens the panel.
//   Hands --bubble "text"       Streams text into the bubble, for design checks.
//   Hands --capture-test        Captures the screen and lists accessibility items of the frontmost app.
//   Hands --demo-overlay        Shows sample marks for 6 seconds.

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

if args.contains("--mcp") {
    MCPBridge.run()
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
