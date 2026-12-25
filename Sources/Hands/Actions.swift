import AppKit
import ApplicationServices
import Vision

/// One step Claude asked Hands to perform. Coordinates are screenshot pixels.
struct Action: Codable {
    var type: String          // click | double_click | right_click | hover | type | set_value | key | menu | scroll | open_app | use_window | wait
    var element: Int?         // accessibility element id, preferred over x/y
    var x: Double?
    var y: Double?
    var text: String?         // type / set_value text, menu path ("File > New"), app name
    var keys: String?         // for key, e.g. "cmd+s", "return"
    var dy: Double?           // for scroll, lines; positive scrolls down
    var dx: Double?           // for scroll, columns; positive scrolls right
    var window: Int?          // for use_window
    var x2: Double?           // drag destination, screenshot pixels
    var y2: Double?
    var to: Int?              // drag destination element id (preferred over x2/y2)
    var ms: Double?           // optional duration for wait, milliseconds (clamped 100...5000)
    var confirmed: Bool?      // set true only after explicit user confirmation for Share/Post/Send/Delete
}

/// Where an agent is working: one app, one window, and what it last saw there.
struct ActionContext {
    let pid: pid_t
    let windowID: CGWindowID?
    let shot: Shot
    let items: [AXItem]
}

/// Carries out actions in the background: through accessibility first, then by sending
/// events straight to the target app, so the user's own mouse pointer and keyboard focus stay put.
/// The exception is iPhone Mirroring, which only takes the real pointer: it is borrowed when the user
/// is away and given back at once.
/// Hard limit that holds whatever the model says: never types into password fields.
@MainActor
enum ActionRunner {
    private static let source = CGEventSource(stateID: .privateState)

    /// iPhone Mirroring (`com.apple.ScreenContinuity`) ignores background `postToPid` events and
    /// only forwards HID-tap events when its window is active and the cursor is over it.
    static func isContinuity(_ pid: pid_t) -> Bool {
        NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.ScreenContinuity"
    }

    /// Open and Save panels ignore events sent to the app. FilePanel does most steps without them; the rest
    /// go through the real pointer and keyboard, like iPhone Mirroring.
    static func isFilePanel(_ ctx: ActionContext) -> Bool { FilePanel.find(ctx) != nil }

    /// True when events must go through the HID tap instead of postToPid.
    static func needsHID(_ ctx: ActionContext) -> Bool { isContinuity(ctx.pid) || isFilePanel(ctx) }

    /// Ensures Hands.app holds Accessibility permission before posting HID events.
    /// Never clicks through or scripts System Settings — stops and tells the user which app needs trust.
    static func ensureContinuityTrust() throws {
        guard AXIsProcessTrusted() else {
            throw HandsError.message("Accessibility permission is missing (AXIsProcessTrusted() == false). Add Hands.app in System Settings → Privacy & Security → Accessibility, then retry.")
        }
    }

    /// Re-queries the live iPhone Mirroring window bounds right before an action so moved windows
    /// map 1:1 and disconnected sessions never click the bare desktop.
    static func freshContinuityWindow(ctx: ActionContext) async throws -> WindowInfo {
        for attempt in 0..<3 {
            if let wid = ctx.windowID, let w = Windows.find(wid), w.frame.width > 10, w.frame.height > 10 {
                return w
            }
            if let w = Windows.front(of: ctx.pid), w.frame.width > 10, w.frame.height > 10 {
                return w
            }
            if let w = Windows.all().first(where: { isContinuity($0.pid) && $0.frame.width > 10 && $0.frame.height > 10 }) {
                return w
            }
            if attempt < 2 {
                try await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        throw HandsError.message("iPhone Mirroring has no active window (phone disconnected or app closed). Refusing to act so events never land on the desktop. Reconnect iPhone Mirroring and call hands_windows.")
    }

    /// Remaps a global point computed from an earlier screenshot into the window's fresh live bounds
    /// (preserving exact Retina/1:1 scaling even if the Mirroring window moved after a reconnect).
    private static func remapContinuityPoint(_ p: CGPoint, from oldBounds: CGRect, to freshBounds: CGRect) -> CGPoint {
        guard oldBounds.width > 0, oldBounds.height > 0, freshBounds.width > 0, freshBounds.height > 0 else { return p }
        let relX = (p.x - oldBounds.minX) / oldBounds.width
        let relY = (p.y - oldBounds.minY) / oldBounds.height
        return CGPoint(x: freshBounds.minX + relX * freshBounds.width,
                       y: freshBounds.minY + relY * freshBounds.height)
    }

    /// Activates an app reliably from a background `.accessory` process on macOS 14+
    /// without blocking the main thread, with an AppleScript fallback when cooperative
    /// activation is ignored (e.g. iPhone Mirroring while another app is frontmost).
    private static func bringToFront(_ app: NSRunningApplication, forceViaAppleScript: Bool = false) {
        if let url = app.bundleURL {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg, completionHandler: nil)
        }
        app.activate(options: .activateAllWindows)
        if forceViaAppleScript, let bundleID = app.bundleIdentifier {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", "tell application id \"\(bundleID)\" to activate"]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
            proc.waitUntilExit()
        }
    }

    /// Runs HID-tap events for iPhone Mirroring, raising it above covering windows, verifying frontmost
    /// focus when required (so keystrokes never leak into other apps), warping the pointer with the
    /// proven 150 ms move delay, then always giving back the user's cursor and front app. Anything the user
    /// types meanwhile is held and passed on to their own app, never to this one.
    static func withContinuityHID(
        at point: CGPoint? = nil,
        needsFocus: Bool = true,
        requireFrontmost: Bool = false,
        moveDelayMicros: useconds_t = 150_000,
        ctx: ActionContext,
        _ body: (CGEventSource?) throws -> Void
    ) throws {
        try ensureContinuityTrust()
        guard UserInput.idle >= UserInput.needed else { throw HandsError.message(UserInput.busyMessage) }
        let started = CFAbsoluteTimeGetCurrent()
        let prevMouse = CGEvent(source: nil)?.location
        let prevApp = NSWorkspace.shared.frontmostApplication
        // Bringing a window forward from another desktop slides the whole screen over there.
        // Never do that to someone who is at their Mac.
        if needsFocus, prevApp?.processIdentifier != ctx.pid, UserInput.idle < UserInput.awaySeconds,
           ctx.windowID.flatMap({ Windows.find($0)?.onScreen }) == false {
            throw HandsError.message(UserInput.otherDesktopMessage)
        }
        var activated = false, warped = false
        UserInput.hold()
        defer {
            UserInput.logBurst(since: started)
            // If the user came back, the pointer is already theirs: don't yank it to where it was.
            if warped, let prevMouse, !UserInput.cameBack(since: started) {
                usleep(15_000)
                CGWarpMouseCursorPosition(prevMouse)
                CGAssociateMouseAndMouseCursorPosition(1)
            }
            if activated, let prevApp, prevApp.processIdentifier != ctx.pid {
                usleep(15_000)
                UserInput.trace("bring user's app back")
                bringToFront(prevApp)
                UserInput.waitForFocus(prevApp.processIdentifier)
            }
            UserInput.release(to: prevApp?.processIdentifier)
        }
        // Something typed since the check above: leave their window in front.
        guard !UserInput.cameBack(since: started) else { throw HandsError.message(UserInput.busyMessage) }
        if needsFocus, let app = NSRunningApplication(processIdentifier: ctx.pid) {
            let wasOffScreen = ctx.windowID.flatMap { Windows.find($0)?.onScreen } == false
            if let wid = ctx.windowID, let axWin = AXSnapshot.axWindow(pid: ctx.pid, windowID: wid) {
                AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(axWin, kAXMainAttribute as CFString, kCFBooleanTrue)
            }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != ctx.pid {
                UserInput.trace("bring target to front")
                bringToFront(app)
                activated = true
            }
            if wasOffScreen, let wid = ctx.windowID {
                // Wait for macOS Space-switch animation to finish before posting HID events.
                for _ in 0..<25 {
                    usleep(30_000)
                    if Windows.find(wid)?.onScreen == true { break }
                }
            }
            // Wait up to 450 ms for iPhone Mirroring to actually become frontmost (avoids focus-click quirk).
            for _ in 0..<15 {
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == ctx.pid { break }
                usleep(30_000)
            }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != ctx.pid {
                bringToFront(app, forceViaAppleScript: true)
                for _ in 0..<15 {
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == ctx.pid { break }
                    usleep(30_000)
                }
            }
            if requireFrontmost && NSWorkspace.shared.frontmostApplication?.processIdentifier != ctx.pid {
                let frontName = NSWorkspace.shared.frontmostApplication?.localizedName ?? "unknown"
                throw HandsError.message("Aborted: the target app did not become frontmost (frontmost is \"\(frontName)\"), so keystrokes/paste were not sent.")
            }
            usleep(120_000)
        }
        let hid = CGEventSource(stateID: .hidSystemState)
        guard !UserInput.cameBack(since: started) else { throw HandsError.message(UserInput.busyMessage) }
        if let point {
            warped = true
            CGWarpMouseCursorPosition(point)
            CGAssociateMouseAndMouseCursorPosition(1)
            if let mv = CGEvent(mouseEventSource: hid, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
                mv.post(tap: .cghidEventTap)
            }
            usleep(moveDelayMicros)
        }
        guard !UserInput.cameBack(since: started) else { throw HandsError.message(UserInput.busyMessage) }
        try body(hid)
    }

    /// Where on screen an action lands, in global CoreGraphics points (top-left origin), if it has a target.
    static func target(of action: Action, in ctx: ActionContext) -> CGPoint? {
        if let id = action.element, let item = ctx.items.first(where: { $0.id == id }) {
            return CGPoint(x: item.frame.midX, y: item.frame.midY)
        }
        if let x = action.x, let y = action.y { return ctx.shot.toGlobal(CGPoint(x: x, y: y)) }
        return nil
    }

    /// Where a drag lands, in global points.
    static func dragTarget(of action: Action, in ctx: ActionContext) -> CGPoint? {
        if let id = action.to, let item = ctx.items.first(where: { $0.id == id }) {
            return CGPoint(x: item.frame.midX, y: item.frame.midY)
        }
        if let x = action.x2, let y = action.y2 { return ctx.shot.toGlobal(CGPoint(x: x, y: y)) }
        return nil
    }

    /// Performs one action. Returns a short past-tense note for the shared history.
    /// When `dryRun == true`, validates trust, live window bounds, and forbidden-button guards without posting HID/AX events.
    static func perform(_ action: Action, in ctx: ActionContext, dryRun: Bool = false) async throws -> String {
        let item = action.element.flatMap { id in ctx.items.first { $0.id == id } }
        var effectiveCtx = ctx
        var point = target(of: action, in: ctx)
        var dragEnd = dragTarget(of: action, in: ctx)
        let name = item.map { "\"\($0.title.isEmpty ? $0.role : $0.title)\"" } ?? "a spot"

        // A hover that needs the real pointer isn't worth taking it for, so say no before anything waits for the user.
        if action.type == "hover" {
            guard point != nil else { throw HandsError.message("I didn't know where to hover. Give an element or x,y.") }
            if needsHID(ctx) {
                throw HandsError.message("Hover isn't possible here: iPhone Mirroring and Open and Save panels only follow the real pointer, and I don't move it just to hover.")
            }
        }
        if !dryRun, let done = try await FilePanel.perform(action, item: item, at: point, name: name, ctx: ctx) { return done }
        // Mirroring and file panels need the real pointer, so never take it while the user is at their Mac.
        if !dryRun, action.type != "wait", needsHID(ctx) { try await UserInput.waitUntilAway() }
        if isContinuity(ctx.pid), action.type != "wait" {
            try ensureContinuityTrust()
            let fresh = try await freshContinuityWindow(ctx: ctx)
            if let p = point {
                let remapped = remapContinuityPoint(p, from: ctx.shot.bounds, to: fresh.frame)
                guard fresh.frame.insetBy(dx: -2, dy: -2).contains(remapped) else {
                    throw HandsError.message("Target point (\(Int(remapped.x)),\(Int(remapped.y))) is outside iPhone Mirroring window [\(Int(fresh.frame.minX)),\(Int(fresh.frame.minY)),\(Int(fresh.frame.width)),\(Int(fresh.frame.height))]. Refusing to act.")
                }
                point = remapped
            }
            if let d = dragEnd {
                let remapped = remapContinuityPoint(d, from: ctx.shot.bounds, to: fresh.frame)
                guard fresh.frame.insetBy(dx: -2, dy: -2).contains(remapped) else {
                    throw HandsError.message("Drag destination (\(Int(remapped.x)),\(Int(remapped.y))) is outside iPhone Mirroring window. Refusing to act.")
                }
                dragEnd = remapped
            }
            let updatedShot = Shot(url: ctx.shot.url, pixelSize: ctx.shot.pixelSize, bounds: fresh.frame)
            effectiveCtx = ActionContext(pid: fresh.pid, windowID: fresh.id, shot: updatedShot, items: ctx.items)
        }

        if dryRun {
            if ["click", "double_click", "right_click"].contains(action.type),
               action.confirmed != true,
               let blocked = await dangerousClickLabel(item: item, at: point, ctx: effectiveCtx) {
                throw HandsError.message("BLOCKED (dry-run): refused to \(action.type) \"\(blocked)\" without explicit confirmation.")
            }
            if ["scroll", "drag"].contains(action.type) {
                let checkPoint = point ?? CGPoint(x: effectiveCtx.shot.bounds.midX, y: effectiveCtx.shot.bounds.midY)
                if action.confirmed != true, let blocked = await dangerousClickLabel(item: nil, at: checkPoint, ctx: effectiveCtx) {
                    throw HandsError.message("BLOCKED (dry-run): refused to \(action.type) near \"\(blocked)\" without explicit confirmation.")
                }
            }
            let coordStr = point.map { " at global (\(Int($0.x)),\(Int($0.y)))" } ?? ""
            let winStr = effectiveCtx.windowID.map { " window=\($0)" } ?? ""
            return "DRY RUN: would \(action.type)\(coordStr)\(winStr) [trusted=\(AXIsProcessTrusted())]"
        }

        switch action.type {
        case "click":
            return try await click(item: item, at: point, name: name, confirmed: action.confirmed == true, ctx: effectiveCtx)
        case "drag":
            guard let from = point, let to = dragEnd else {
                throw HandsError.message("A drag needs a start (element or x,y) and an end (to or x2,y2).")
            }
            // iPhone Mirroring ignores CGEvent leftMouseDragged; map swipes to scroll-wheel events at window center.
            if isContinuity(effectiveCtx.pid) {
                if action.confirmed != true {
                    if let blocked = await dangerousClickLabel(item: nil, at: from, ctx: effectiveCtx) {
                        throw HandsError.message("BLOCKED: refused to swipe near \"\(blocked)\" without explicit confirmation.")
                    }
                    if let blocked = await dangerousClickLabel(item: nil, at: to, ctx: effectiveCtx) {
                        throw HandsError.message("BLOCKED: refused to swipe near \"\(blocked)\" without explicit confirmation.")
                    }
                }
                let center = CGPoint(x: effectiveCtx.shot.bounds.midX, y: effectiveCtx.shot.bounds.midY)
                return try mirrorSwipe(dy: Double(from.y - to.y), dx: Double(from.x - to.x), at: center, ctx: effectiveCtx)
            }
            // A slider (or anything with a range) is set directly: reliable, and works in the background.
            if let item, let v = sliderValue(item, at: to) {
                if let reached = try await setSlider(item.element, to: v.doubleValue) {
                    return "moved \(name) to \(String(format: "%.3g", reached))"
                }
            }
            // Otherwise send the drag to the app, then check the window actually changed where it
            // was picked up or dropped. Many apps only take drags from the real mouse.
            let before = try? await ScreenGrabber.image(window: effectiveCtx.windowID ?? 0)
            try postDrag(from: from, to: to, ctx: effectiveCtx)
            try await Task.sleep(nanoseconds: 350_000_000)
            if let before, let after = try? await ScreenGrabber.image(window: effectiveCtx.windowID ?? 0),
               ScreenGrabber.change(before, after, around: from) < 0.002, ScreenGrabber.change(before, after, around: to) < 0.002 {
                throw HandsError.message("The app ignored the drag from the background (nothing moved). It may only accept drags from the real mouse.")
            }
            let dest = action.to.flatMap { id in effectiveCtx.items.first { $0.id == id } }.map { "\"\($0.title.isEmpty ? $0.role : $0.title)\"" } ?? "a spot"
            return "dragged \(name) to \(dest)"
        case "hover":
            guard let point else { throw HandsError.message("I didn't know where to hover. Give an element or x,y.") }
            // Arrive from a few points away, as a pointer does: a view only notices a pointer that moves onto it.
            hover(CGPoint(x: point.x - 4, y: point.y - 3), ctx: effectiveCtx)
            hover(point, ctx: effectiveCtx)
            // Tooltips, menus and highlights that open on hover need a moment to show before the next look.
            try await Task.sleep(nanoseconds: 250_000_000)
            return "hovered over \(name) (sent to that app only, so an app that only follows the real pointer may ignore it; look to check)"
        case "double_click":
            guard let point else { throw HandsError.message("I didn't know where to double-click.") }
            if action.confirmed != true, let blocked = await dangerousClickLabel(item: item, at: point, ctx: effectiveCtx) {
                throw HandsError.message("BLOCKED: refused to double-click \"\(blocked)\" without explicit confirmation.")
            }
            try postClick(at: point, count: 2, right: false, ctx: effectiveCtx)
            return "double-clicked \(name)"
        case "right_click":
            if let item, AXUIElementPerformAction(item.element, kAXShowMenuAction as CFString) == .success { return "opened the menu on \(name)" }
            guard let point else { throw HandsError.message("I didn't know where to right-click.") }
            try postClick(at: point, count: 1, right: true, ctx: effectiveCtx)
            return "right-clicked \(name)"
        case "type":
            let text = action.text ?? ""
            return try await typeText(text, into: item?.element, at: item == nil ? point : nil, confirmed: action.confirmed == true, ctx: effectiveCtx)
        case "set_value":
            guard let item else { throw HandsError.message("I need a field to set.") }
            if isSecure(item.element) { throw HandsError.message("That's a password field. Please type it yourself.") }
            try await replaceText(action.text ?? "", in: item.element, ctx: effectiveCtx)
            return "set \(name) to \"\((action.text ?? "").prefix(60))\""
        case "key":
            let combo = KeyNames.canonical(action.keys ?? "")
            if needsHID(effectiveCtx) {
                try pressKeys(combo, pid: effectiveCtx.pid, ctx: effectiveCtx)
                return "pressed \(combo)"
            }
            // A shortcut that belongs to a menu command (cmd+w, cmd+s…) is that command: run it the way
            // menu commands are run, since the key alone does nothing while the app is in the background.
            if item == nil, let hit = menuItem(forKeys: combo, pid: effectiveCtx.pid) {
                return try runMenuItem(hit, ctx: effectiveCtx) + " (\(combo))"
            }
            // With an element, the key goes to that field; otherwise to whatever has focus in the agent's window.
            try withKeyboard(effectiveCtx, focusing: item?.element) { try pressKeys(combo, pid: effectiveCtx.pid) }
            return "pressed \(combo)"
        case "menu":
            let path = action.text ?? ""
            do { return try runMenuItem(try menuItem(path: path, pid: effectiveCtx.pid), ctx: effectiveCtx) }
            catch {
                // Window commands work even when an app names or places them differently.
                let last = path.split(separator: ">").last.map(String.init) ?? path
                if let done = windowCommand(last.trimmingCharacters(in: .whitespaces), ctx: effectiveCtx) { return done }
                throw error
            }
        case "scroll":
            let dx = action.dx ?? 0
            let dy = action.dy ?? (dx == 0 ? 3 : 0)
            let defaultPoint = CGPoint(x: effectiveCtx.shot.bounds.midX, y: effectiveCtx.shot.bounds.midY)
            return try await scroll(dy: dy, dx: dx, at: point ?? defaultPoint, confirmed: action.confirmed == true, ctx: effectiveCtx)
        case "wait":
            let ms = max(100, min(5000, action.ms ?? 800))
            try await Task.sleep(nanoseconds: UInt64(ms * 1_000_000))
            return "waited"
        default:
            throw HandsError.message("I don't know how to \(action.type).")
        }
    }

    // MARK: Accessibility

    /// Presses an element without the mouse: press, else pick/select it, else confirm it.
    static func press(_ item: AXItem) -> Bool { press(item.element, role: item.role) }

    static func press(_ el: AXUIElement, role: String) -> Bool {
        lastPressUnanswered = false
        let result = AXUIElementPerformAction(el, kAXPressAction as CFString)
        if result == .success { return true }
        // A slow app can carry out the press without answering in time. Trying another way would press it twice.
        if result == .cannotComplete { lastPressUnanswered = true; return true }
        if ["Row", "OutlineRow", "Cell", "Tab"].contains(role),
           AXUIElementSetAttributeValue(el, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success { return true }
        if AXUIElementPerformAction(el, kAXPickAction as CFString) == .success { return true }
        return AXUIElementPerformAction(el, kAXConfirmAction as CFString) == .success
    }

    /// Whether the app hadn't answered the last `press` when Hands stopped waiting for it.
    private static var lastPressUnanswered = false

    /// How far behind the Mac is: 1 when it keeps up, more when far more work is waiting than it has cores for.
    nonisolated static var lag: Double {
        var load = 0.0
        guard getloadavg(&load, 1) == 1 else { return 1 }
        return min(6, max(1, load / Double(2 * ProcessInfo.processInfo.activeProcessorCount)))
    }

    struct MenuHit {
        let element: AXUIElement
        let title: String
        var enabled: Bool { (AXSnapshot.attributeBool(element, kAXEnabledAttribute as String)) ?? true }
    }

    /// Finds a menu command by path, e.g. "File > New Document", through accessibility.
    static func menuItem(path: String, pid: pid_t) throws -> MenuHit {
        let parts = path.split(separator: ">").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let app = AXUIElementCreateApplication(pid)
        guard var current = AXSnapshot.element(app, kAXMenuBarAttribute as String), !parts.isEmpty else {
            throw HandsError.message("I couldn't reach that app's menus.")
        }
        for (i, part) in parts.enumerated() {
            var kids = AXSnapshot.elements(current, kAXChildrenAttribute as String)
            // Menu bar items and menu items keep their items inside a child menu.
            if kids.count == 1, AXSnapshot.string(kids[0], kAXRoleAttribute as String) == "AXMenu" {
                kids = AXSnapshot.elements(kids[0], kAXChildrenAttribute as String)
            }
            let titles = kids.map { menuKey(AXSnapshot.string($0, kAXTitleAttribute as String) ?? "") }
            let want = menuKey(part)
            guard let idx = titles.firstIndex(of: want) ?? titles.firstIndex(where: { $0.hasPrefix(want) }) else {
                throw HandsError.message("I couldn't find \(parts[i]) in the menu.")
            }
            current = kids[idx]
        }
        return MenuHit(element: current, title: AXSnapshot.string(current, kAXTitleAttribute as String) ?? path)
    }

    /// Menu titles compared loosely: case, "…" and British or American spelling ("Minimise", "Minimize").
    private static func menuKey(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "…", with: "...").replacingOccurrences(of: "ize", with: "ise")
    }

    /// The menu command a shortcut like "cmd+shift+s" stands for, if the app has one.
    static func menuItem(forKeys combo: String, pid: pid_t) -> MenuHit? {
        let parts = combo.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.contains(where: { $0 == "cmd" || $0 == "command" }),
              let key = parts.last, key.count == 1 else { return nil }
        // Accessibility's modifier mask: shift 1, option 2, control 4; command is implied.
        var mask = 0
        if parts.contains("shift") { mask |= 1 }
        if parts.contains(where: { $0 == "opt" || $0 == "option" || $0 == "alt" }) { mask |= 2 }
        if parts.contains(where: { $0 == "ctrl" || $0 == "control" }) { mask |= 4 }
        let app = AXUIElementCreateApplication(pid)
        guard let bar = AXSnapshot.element(app, kAXMenuBarAttribute as String) else { return nil }
        var queue = AXSnapshot.elements(bar, kAXChildrenAttribute as String).dropFirst().map { $0 }   // skip the Apple menu
        var seen = 0
        while !queue.isEmpty, seen < 3000 {
            let el = queue.removeFirst()
            seen += 1
            if let ch = AXSnapshot.string(el, kAXMenuItemCmdCharAttribute as String), ch.lowercased() == key,
               Int(AXSnapshot.number(el, kAXMenuItemCmdModifiersAttribute as String) ?? 0) == mask {
                return MenuHit(element: el, title: AXSnapshot.string(el, kAXTitleAttribute as String) ?? combo)
            }
            queue += AXSnapshot.elements(el, kAXChildrenAttribute as String)
        }
        return nil
    }

    /// Runs a menu command. Commands for a window (Close, Save, Copy…) are greyed out while the app is
    /// in the background, because nothing in it is active. Window commands are done with the window's
    /// own buttons instead; anything else is reported rather than pretended.
    static func runMenuItem(_ hit: MenuHit, ctx: ActionContext) throws -> String {
        // If the user is in that app in another window, its menus act on their window, not ours.
        if NSRunningApplication(processIdentifier: ctx.pid)?.isActive == true,
           !inTargetWindow(AXSnapshot.focusedWindowFrame(pid: ctx.pid), ctx) {
            if let done = windowCommand(hit.title, ctx: ctx) { return done }
            throw HandsError.message("You're using that app in another window, and \(hit.title) would act on yours, so I'll wait.")
        }
        if hit.enabled {
            guard AXUIElementPerformAction(hit.element, kAXPressAction as CFString) == .success else {
                throw HandsError.message("\(hit.title) didn't respond.")
            }
            return "chose \(hit.title) from the menu"
        }
        if let done = windowCommand(hit.title, ctx: ctx) { return done }
        if Config.backgroundKeyWindow, let done = try pressPrimed(hit, ctx: ctx) { return done }
        let app = NSRunningApplication(processIdentifier: ctx.pid)?.localizedName ?? "the app"
        throw HandsError.message("\(hit.title) is greyed out while \(app) is in the background (it needs the app in front), so I didn't do it. Use a button in the window, or ask the user to bring \(app) forward.")
    }

    /// A command that is greyed out only because the app is in the background: tell the app (and nothing
    /// else) that the agent's window is its active one, and if the command is offered now, choose it, then
    /// put the app back as it was. Nil when that didn't make the command available, so the caller reports
    /// it as not done. Only with `Config.backgroundKeyWindow` on.
    private static func pressPrimed(_ hit: MenuHit, ctx: ActionContext) throws -> String? {
        guard let id = ctx.windowID, NSRunningApplication(processIdentifier: ctx.pid)?.isActive != true else { return nil }
        let front = NSWorkspace.shared.frontmostApplication, began = CFAbsoluteTimeGetCurrent()
        _ = UserInput.idle   // start watching the user, so a switch of apps they make themselves isn't blamed on this
        let previous = AXSnapshot.focusedWindow(pid: ctx.pid).flatMap { AXSnapshot.cgWindowID(of: $0) }
        guard let primed = KeyWindowPrimer.makeKey(pid: ctx.pid, windowID: id, previous: previous, activate: true,
                                                   isKey: { inTargetWindow(AXSnapshot.focusedWindowFrame(pid: ctx.pid), ctx) }) else { return nil }
        defer {
            KeyWindowPrimer.handBack(primed)
            _ = userKeptFront(front, since: began, target: ctx.pid)
        }
        guard userKeptFront(front, since: began, target: ctx.pid) else { return nil }
        // Apps work out which commands apply a moment after their active window changes.
        for _ in 0..<6 where !hit.enabled { usleep(60_000) }
        guard hit.enabled else { return nil }
        guard AXUIElementPerformAction(hit.element, kAXPressAction as CFString) == .success else {
            throw HandsError.message("\(hit.title) didn't respond.")
        }
        // Let the command start before the app is told it is in the background again.
        usleep(150_000)
        return "chose \(hit.title) from the menu"
    }

    /// The safety net for the key-window primer: the app the user is in must still be the one in front.
    /// If it changed with no touch from the user, the primer did it: give their app back at once and stop
    /// using the primer until Hands restarts. False means don't go on.
    private static func userKeptFront(_ front: NSRunningApplication?, since began: CFAbsoluteTime, target: pid_t) -> Bool {
        let now = NSWorkspace.shared.frontmostApplication
        if now?.processIdentifier == front?.processIdentifier { return true }
        // They switched apps themselves in that moment: nothing to undo.
        if UserInput.cameBack(since: began) { return true }
        KeyWindowPrimer.distrusted = true
        NSLog("Hands: the key-window primer changed the front app, so it is switched off until Hands restarts")
        if let front, now?.processIdentifier == target {
            bringToFront(front)
            UserInput.waitForFocus(front.processIdentifier)
        }
        return false
    }

    /// Close, minimise, zoom and full screen, done with the window's own controls, which work in the background.
    static func windowCommand(_ title: String, ctx: ActionContext) -> String? {
        let t = title.lowercased().replacingOccurrences(of: "…", with: "").trimmingCharacters(in: .whitespaces)
        guard let id = ctx.windowID, let window = AXSnapshot.axWindow(pid: ctx.pid, windowID: id) else { return nil }
        func pressButton(_ attr: String) -> Bool {
            guard let b = AXSnapshot.element(window, attr) else { return false }
            return AXUIElementPerformAction(b, kAXPressAction as CFString) == .success
        }
        switch t {
        case "close", "close window":
            return pressButton(kAXCloseButtonAttribute as String) ? "closed the window" : nil
        case "minimize", "minimise":
            return pressButton(kAXMinimizeButtonAttribute as String) ? "minimised the window" : nil
        case "zoom":
            return pressButton(kAXZoomButtonAttribute as String) ? "zoomed the window" : nil
        case "enter full screen", "exit full screen", "toggle full screen":
            let on = AXSnapshot.attributeBool(window, "AXFullScreen") ?? false
            return AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, (!on) as CFBoolean) == .success
                ? (on ? "left full screen" : "went full screen") : nil
        default:
            return nil
        }
    }

    /// True when `frame` is the agent's window, or a sheet/popover/dialog attached inside it
    /// (such as Finder's Go to Folder, Save, or Share sheet).
    static func inTargetWindow(_ frame: CGRect?, _ ctx: ActionContext) -> Bool {
        guard let id = ctx.windowID else { return true }
        guard let frame, let w = Windows.find(id) else { return false }
        if AXSnapshot.sameFrame(frame, w.frame) { return true }
        let inter = frame.intersection(w.frame)
        let area = frame.width * frame.height
        return area > 0 && (inter.width * inter.height) / area >= 0.5
    }

    static func isSecure(_ el: AXUIElement) -> Bool {
        AXSnapshot.string(el, kAXSubroleAttribute as String) == (kAXSecureTextFieldSubrole as String)
    }

    // MARK: Typing

    /// Runs Vision OCR over a live window capture and returns recognized lines (lowercased).
    private static func recognizeWindowText(windowID: CGWindowID) async -> [String] {
        guard let (img, _) = try? await ScreenGrabber.image(window: windowID) else { return [] }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .fast
        req.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: img, options: [:])
        try? handler.perform([req])
        return (req.results ?? []).compactMap { $0.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// Sends a Cmd+<keyCode> shortcut inside an already-focused Continuity HID block.
    private static func postContinuityCmdKey(_ keyCode: CGKeyCode, hid: CGEventSource?) {
        CGEvent(keyboardEventSource: hid, virtualKey: 55, keyDown: true)?.post(tap: .cghidEventTap)
        usleep(30_000)
        for keyDown in [true, false] {
            let e = CGEvent(keyboardEventSource: hid, virtualKey: keyCode, keyDown: keyDown)
            e?.flags = .maskCommand
            e?.post(tap: .cghidEventTap)
            usleep(40_000)
        }
        CGEvent(keyboardEventSource: hid, virtualKey: 55, keyDown: false)?.post(tap: .cghidEventTap)
        usleep(30_000)
    }

    /// Types into iPhone Mirroring via Universal Clipboard (pbcopy + Cmd+A + Cmd+V) with frontmost
    /// verification, "Pasting from…" banner waiting, OCR verification, retry, and clipboard restoration.
    private static func typeTextContinuity(_ text: String, at point: CGPoint?, confirmed: Bool, ctx: ActionContext) async throws -> String {
        if let point, !confirmed, let blocked = await dangerousClickLabel(item: nil, at: point, ctx: ctx) {
            throw HandsError.message("BLOCKED: refused to tap \"\(blocked)\" to type without explicit confirmation.")
        }
        let began = CFAbsoluteTimeGetCurrent()
        let clipboard = BorrowedClipboard()
        defer { clipboard.giveBack() }

        if let point {
            try withContinuityHID(at: point, needsFocus: true, requireFrontmost: true, moveDelayMicros: 150_000, ctx: ctx) { hid in
                for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                    guard let e = CGEvent(mouseEventSource: hid, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else { continue }
                    e.setIntegerValueField(.mouseEventClickState, value: 1)
                    e.post(tap: .cghidEventTap)
                    usleep(type == .leftMouseDown ? 90_000 : 80_000)
                }
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }

        // Build a verification snippet (longest word >= 4 chars from first line) so we can verify via OCR.
        let verifyToken = text
            .components(separatedBy: .whitespacesAndNewlines)
            .map { $0.trimmingCharacters(in: .punctuationCharacters).lowercased() }
            .first(where: { $0.count >= 4 && $0.allSatisfy(\.isASCII) })

        var verified = false
        var sawAllowPaste = false
        for attempt in 1...2 {
            clipboard.lend(text)
            // Universal Clipboard needs ~1.8s to sync to the iPhone before Cmd+V.
            try await Task.sleep(nanoseconds: attempt == 1 ? 1_800_000_000 : 1_400_000_000)

            guard !UserInput.cameBack(since: began) else { throw HandsError.message(UserInput.busyMessage) }

            // Cmd+A to replace any existing text cleanly (so retries never duplicate), then Cmd+V, in one go:
            // the wait above and the one below leave the user's own app in front.
            try withContinuityHID(needsFocus: true, requireFrontmost: true, ctx: ctx) { hid in
                postContinuityCmdKey(0, hid: hid)   // kVK_ANSI_A
                usleep(300_000)
                guard !UserInput.cameBack(since: began) else { throw HandsError.message(UserInput.busyMessage) }
                postContinuityCmdKey(9, hid: hid)   // kVK_ANSI_V
                usleep(150_000)
            }
            try await Task.sleep(nanoseconds: 2_800_000_000)

            guard let wid = ctx.windowID else { verified = true; break }
            var ocrLines = await recognizeWindowText(windowID: wid)
            var joined = ocrLines.joined(separator: " ").lowercased()

            // Wait up to ~10s while iOS displays the "Pasting from '<Mac>'…" Universal Clipboard banner.
            for _ in 0..<5 where joined.contains("pasting from") {
                try await Task.sleep(nanoseconds: 1_500_000_000)
                ocrLines = await recognizeWindowText(windowID: wid)
                joined = ocrLines.joined(separator: " ").lowercased()
            }
            if joined.contains("allow paste") {
                sawAllowPaste = true
                break
            }
            if let token = verifyToken {
                if joined.contains(token) {
                    verified = true
                    break
                }
            } else {
                verified = true
                break
            }
        }

        if sawAllowPaste {
            return "pasted \"\(text.prefix(60))\" (iOS \"Allow Paste\" prompt is visible — tap Allow Paste to finish)"
        }
        if verified {
            return "pasted \"\(text.prefix(60))\" (verified)"
        }
        return "pasted \"\(text.prefix(60))\" (could not confirm via OCR — check screenshot)"
    }

    /// Types into a field without taking keyboard focus from the user: inserts through
    /// accessibility when the field allows it, else sends keystrokes to that app only.
    /// On iPhone Mirroring, uses Universal Clipboard paste (Cmd+A + Cmd+V) with frontmost verification.
    static func typeText(_ text: String, into element: AXUIElement?, at point: CGPoint?, confirmed: Bool = false, ctx: ActionContext) async throws -> String {
        if isContinuity(ctx.pid) {
            return try await typeTextContinuity(text, at: point, confirmed: confirmed, ctx: ctx)
        }
        if isFilePanel(ctx) {
            if let point { try postClick(at: point, count: 1, right: false, ctx: ctx); usleep(150_000) }
            try withContinuityHID(needsFocus: true, requireFrontmost: true, ctx: ctx) { hid in
                let utf16 = Array(text.utf16)
                var index = 0
                while index < utf16.count {
                    if index > 0, UserInput.idle < UserInput.needed { throw HandsError.message("Stopped typing part-way because the user came back to their Mac. Look again before going on.") }
                    let chunk = Array(utf16[index..<min(index + 16, utf16.count)])
                    for keyDown in [true, false] {
                        let e = CGEvent(keyboardEventSource: hid, virtualKey: 0, keyDown: keyDown)
                        chunk.withUnsafeBufferPointer { e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: $0.baseAddress) }
                        e?.post(tap: .cghidEventTap)
                    }
                    usleep(15_000)
                    index += 16
                }
            }
            return "typed \"\(text.prefix(60))\" (file panel)"
        }
        if element == nil, let point { try postClick(at: point, count: 1, right: false, ctx: ctx); usleep(150_000) }
        var target = element
        if target == nil {
            // The app's focused field may be in another of its windows; only use it when it's in ours.
            let focused = AXSnapshot.focusedElement(pid: ctx.pid)
            if let focused, inTargetWindow(AXSnapshot.windowFrame(of: focused), ctx) { target = focused }
            // With the primer on, the window can be made the app's key window first; the check is repeated below.
            else if !Config.backgroundKeyWindow { throw HandsError.message(unfocusedNote) }
        }
        if let target {
            if isSecure(target) { throw HandsError.message("That's a password field. Please type it yourself.") }
            AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            let before = AXSnapshot.string(target, kAXValueAttribute as String) ?? ""
            // Web pages apply accessibility edits a moment later, so wait for the change before trying
            // anything else; otherwise the text can arrive twice.
            let applied = { () -> Bool in
                for _ in 0..<10 { usleep(80_000); if (AXSnapshot.string(target, kAXValueAttribute as String) ?? "") != before { return true } }
                return false
            }
            // 1. Insert at the caret, like dictation does.
            let insert = AXUIElementSetAttributeValue(target, kAXSelectedTextAttribute as CFString, text as CFString)
            if insert == .success, applied() { return "typed \"\(text.prefix(60))\"" }
            // 2. Fields that only take a whole value: set it, but only when that can't duplicate anything.
            if insert != .success, before.isEmpty,
               AXUIElementSetAttributeValue(target, kAXValueAttribute as CFString, text as CFString) == .success, applied() { return "typed \"\(text.prefix(60))\"" }
        }
        try withKeyboard(ctx, focusing: target) {
            if target == nil {
                // No field was given, and the window has only just been made its app's key window: the keys go
                // to whatever has the cursor there, so be sure something in this window does, and what it is.
                guard let focused = AXSnapshot.focusedElement(pid: ctx.pid),
                      inTargetWindow(AXSnapshot.windowFrame(of: focused), ctx) else { throw HandsError.message(unfocusedNote) }
                if isSecure(focused) { throw HandsError.message("That's a password field. Please type it yourself.") }
            }
            let utf16 = Array(text.utf16)
            var index = 0
            while index < utf16.count {
                let chunk = Array(utf16[index..<min(index + 16, utf16.count)])
                for keyDown in [true, false] {
                    let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown)
                    chunk.withUnsafeBufferPointer { e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: $0.baseAddress) }
                    e?.postToPid(ctx.pid)
                }
                usleep(12_000)
                index += 16
            }
        }
        return "typed \"\(text.prefix(60))\""
    }

    private static let unfocusedNote = "The text box in that window isn't focused, so typing could land in another window. Give an element to type into."

    /// Replaces a field's whole contents. Native fields take a new value directly; web editors
    /// get their text selected through accessibility, deleted, and the new text typed paragraph by paragraph.
    static func replaceText(_ text: String, in el: AXUIElement, ctx: ActionContext) async throws {
        let current = { AXSnapshot.string(el, kAXValueAttribute as String) ?? "" }
        if AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, text as CFString) == .success {
            for _ in 0..<8 { usleep(80_000); if current() == text { return } }
        }
        try withKeyboard(ctx, focusing: el) {
            for _ in 0..<3 where !current().isEmpty {
                var all = CFRange(location: 0, length: (current() as NSString).length)
                if let range = AXValueCreate(.cfRange, &all) {
                    AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, range)
                    usleep(100_000)
                }
                try pressKeys("delete", pid: ctx.pid)
                usleep(250_000)
            }
        }
        guard current().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw HandsError.message("I couldn't clear that field from the background.")
        }
        let paragraphs = text.components(separatedBy: "\n")
        for (i, p) in paragraphs.enumerated() {
            if i > 0 { try withKeyboard(ctx, focusing: el) { try pressKeys("return", pid: ctx.pid) } }
            if !p.isEmpty { _ = try await typeText(p, into: el, at: nil, ctx: ctx) }
        }
    }

    /// Keystrokes go to an app's main window. If the agent's window isn't it, quietly make it the main
    /// window (the app stays behind the user's work, nothing comes forward), send the keys to that app
    /// alone, then hand the main window back. Refuses if the keys could land anywhere else.
    /// With `Config.backgroundKeyWindow` on, the window is first made the app's key window without being
    /// raised (see `KeyWindowPrimer`), which also works for a window on this desktop; if that isn't
    /// available or doesn't take, everything below is as it was.
    static func withKeyboard(_ ctx: ActionContext, focusing target: AXUIElement?, _ body: () throws -> Void) throws {
        var restore: AXUIElement?
        var primed: KeyWindowPrimer.Primed?
        var mismatch = !inTargetWindow(AXSnapshot.focusedWindowFrame(pid: ctx.pid), ctx)
        // Never move focus inside the app the user is working in: that would change their screen.
        if mismatch, NSRunningApplication(processIdentifier: ctx.pid)?.isActive == true {
            throw HandsError.message("You're using that app in another window right now, so I'll wait rather than take its focus.")
        }
        let front = NSWorkspace.shared.frontmostApplication, began = CFAbsoluteTimeGetCurrent()
        if mismatch, Config.backgroundKeyWindow, let id = ctx.windowID {
            _ = UserInput.idle   // start watching the user, so a switch of apps they make themselves isn't blamed on this
            let previous = AXSnapshot.focusedWindow(pid: ctx.pid).flatMap { AXSnapshot.cgWindowID(of: $0) }
            primed = KeyWindowPrimer.makeKey(pid: ctx.pid, windowID: id, previous: previous,
                                             isKey: { inTargetWindow(AXSnapshot.focusedWindowFrame(pid: ctx.pid), ctx) })
            if let p = primed {
                guard userKeptFront(front, since: began, target: ctx.pid) else {
                    KeyWindowPrimer.handBack(p)
                    throw HandsError.message("Making that window active in the background disturbed the app in front, so I put it back and didn't type.")
                }
                mismatch = false
            }
        }
        // Making a window its app's main window also brings it forward, so only do it where the user
        // can't see it happen: when the agent's window is on another desktop.
        if mismatch, let id = ctx.windowID, Windows.find(id)?.onScreen == true {
            throw HandsError.message("Typing there would bring that window forward on your screen, so I didn't. Use an element I can fill directly, or a menu.")
        }
        if mismatch, let id = ctx.windowID,
           let ours = AXSnapshot.axWindow(pid: ctx.pid, windowID: id) {
            // Hand the main window back afterwards only if that one is also off this desktop;
            // re-raising a window the user can see would change their screen.
            if let prev = AXSnapshot.focusedWindow(pid: ctx.pid), let prevID = AXSnapshot.cgWindowID(of: prev),
               Windows.find(prevID)?.onScreen == false {
                restore = prev
            }
            AXUIElementSetAttributeValue(ours, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(ours, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            usleep(150_000)
        }
        defer {
            if let restore {
                usleep(150_000)
                AXUIElementSetAttributeValue(restore, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementSetAttributeValue(restore, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
            if let primed {
                // The keys are still waiting in the app's queue: let it read them before its key window changes back.
                usleep(200_000)
                KeyWindowPrimer.handBack(primed)
                _ = userKeptFront(front, since: began, target: ctx.pid)
            }
        }
        if let target { AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue); usleep(80_000) }
        guard inTargetWindow(AXSnapshot.focusedWindowFrame(pid: ctx.pid), ctx) else {
            throw HandsError.message("That app wouldn't let this window take its keyboard focus from the background, so I didn't type.")
        }
        if let target, let focused = AXSnapshot.focusedElement(pid: ctx.pid), !CFEqual(focused, target) {
            throw HandsError.message("I couldn't put the cursor in that field from the background, so I didn't type.")
        }
        try body()
    }

    static func pressKeys(_ combo: String, pid: pid_t, ctx: ActionContext? = nil) throws {
        var flags: CGEventFlags = []
        var keyCode: CGKeyCode?
        for part in combo.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch part {
            case "cmd", "command": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default: keyCode = keyCodes[part]
            }
        }
        guard let keyCode else { throw HandsError.message("I don't know the key \(combo).") }
        if isContinuity(pid) || (ctx.map(isFilePanel) ?? false) {
            let effectiveCtx = ctx ?? ActionContext(pid: pid, windowID: Windows.front(of: pid)?.id, shot: Shot(url: URL(fileURLWithPath: "/dev/null"), pixelSize: .zero, bounds: .zero), items: [])
            try withContinuityHID(needsFocus: true, requireFrontmost: true, ctx: effectiveCtx) { hid in
                if flags.contains(.maskCommand) {
                    CGEvent(keyboardEventSource: hid, virtualKey: 55, keyDown: true)?.post(tap: .cghidEventTap)
                    usleep(30_000)
                }
                for keyDown in [true, false] {
                    let e = CGEvent(keyboardEventSource: hid, virtualKey: keyCode, keyDown: keyDown)
                    e?.flags = flags
                    e?.post(tap: .cghidEventTap)
                    usleep(40_000)
                }
                if flags.contains(.maskCommand) {
                    CGEvent(keyboardEventSource: hid, virtualKey: 55, keyDown: false)?.post(tap: .cghidEventTap)
                    usleep(30_000)
                }
            }
            return
        }
        for keyDown in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: keyDown)
            e?.flags = flags
            e?.postToPid(pid)
            usleep(30_000)
        }
    }

    // MARK: Mouse, sent to the app only

    /// Places a mouse event at `p` inside the agent's window, as if the pointer were there.
    private static func stamp(_ e: CGEvent, at p: CGPoint, ctx: ActionContext) {
        e.location = p
        if let w = ctx.windowID {
            e.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(w))
            e.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(w))
        }
    }

    /// Moves an invisible pointer over `p` for that app only, so hover states and the view under it are ready.
    static func hover(_ p: CGPoint, ctx: ActionContext) {
        guard let e = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left) else { return }
        stamp(e, at: p, ctx: ctx)
        e.postToPid(ctx.pid)
        usleep(40_000)
    }

    /// Clicks inside the target window by sending the events to that app alone, after hovering there
    /// like a real pointer. The user's pointer stays where they left it.
    static func postClick(at point: CGPoint, count: Int, right: Bool, ctx: ActionContext) throws {
        let down: CGEventType = right ? .rightMouseDown : .leftMouseDown
        let up: CGEventType = right ? .rightMouseUp : .leftMouseUp
        let button: CGMouseButton = right ? .right : .left
        if needsHID(ctx) {
            try withContinuityHID(at: point, needsFocus: true, requireFrontmost: true, moveDelayMicros: 150_000, ctx: ctx) { hid in
                for clickNumber in 1...max(1, count) {
                    for type in [down, up] {
                        guard let e = CGEvent(mouseEventSource: hid, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { continue }
                        e.setIntegerValueField(.mouseEventClickState, value: Int64(clickNumber))
                        e.post(tap: .cghidEventTap)
                        // Proven iOS tap timing: 90 ms hold between mouseDown and mouseUp so iOS registers the tap.
                        usleep(type == down ? 90_000 : 50_000)
                    }
                }
            }
            return
        }
        hover(point, ctx: ctx)
        for clickNumber in 1...max(1, count) {
            for type in [down, up] {
                guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { continue }
                e.setIntegerValueField(.mouseEventClickState, value: Int64(clickNumber))
                stamp(e, at: point, ctx: ctx)
                e.postToPid(ctx.pid)
                usleep(type == down ? 30_000 : 60_000)
            }
        }
    }

    /// A before/after check of the agent's window: did anything change near `p`, or anywhere in it?
    /// With no capture available it can't tell, and says yes.
    private struct Watch {
        let before: (CGImage, CGRect)?
        let windowID: CGWindowID

        static func start(_ ctx: ActionContext) async -> Watch {
            Watch(before: try? await ScreenGrabber.image(window: ctx.windowID ?? 0), windowID: ctx.windowID ?? 0)
        }

        func changed(near p: CGPoint?, radius: CGFloat = 60, anywhere: Bool = true) async -> Bool {
            guard let before, let after = try? await ScreenGrabber.image(window: windowID) else { return true }
            if let p, ScreenGrabber.change(before, after, around: p, radius: radius) > 0.002 { return true }
            guard anywhere else { return false }
            let b = after.1
            return ScreenGrabber.change(before, after, around: CGPoint(x: b.midX, y: b.midY), radius: max(b.width, b.height) / 2) > 0.002
        }

        /// Looks every few frames until the window changes, for at most `seconds`. True as soon as it does.
        func changes(near p: CGPoint?, within seconds: TimeInterval) async throws -> Bool {
            guard before != nil else { try await Task.sleep(nanoseconds: UInt64(min(seconds, 0.3) * 1e9)); return true }
            let end = Date().addingTimeInterval(seconds)
            repeat {
                try await Task.sleep(nanoseconds: 50_000_000)
                if await changed(near: p) { return true }
            } while Date() < end
            return false
        }
    }

    /// Exact button labels that publish, send, delete, discard, or spend money — blocked unless `confirmed == true`.
    /// Users can extend this deny-list via `~/Library/Application Support/Hands/forbidden-buttons.txt` (one label per line).
    private static let defaultBlockedLabels: Set<String> = [
        "share", "post", "publish", "send", "delete", "discard", "pay", "buy", "purchase",
        "share now", "share reel", "share trial", "post now", "publish now", "send now",
        "delete draft", "delete post", "delete reel",
        "discard draft", "discard edits", "discard changes",
        "confirm order", "place order", "submit order",
    ]

    static var blockedExactLabels: Set<String> {
        var labels = defaultBlockedLabels
        let custom = Config.supportDir.appendingPathComponent("forbidden-buttons.txt")
        if let raw = try? String(contentsOf: custom, encoding: .utf8) {
            for line in raw.components(separatedBy: .newlines) {
                let cleaned = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !cleaned.isEmpty && !cleaned.hasPrefix("#") { labels.insert(cleaned) }
            }
        }
        return labels
    }

    /// Checks whether a button label (from AX or on-device Vision OCR of the live window within a
    /// forbidden-zone margin around `point`) is a protected publish/send/delete/discard/pay action.
    static func dangerousClickLabel(item: AXItem?, at point: CGPoint?, ctx: ActionContext, image: (CGImage, CGRect)? = nil) async -> String? {
        let blocked = blockedExactLabels
        if let title = item?.title.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            if blocked.contains(title.lowercased()) { return title }
        }
        guard let point, let wid = ctx.windowID else { return nil }
        var shot = image
        if shot == nil { shot = try? await ScreenGrabber.image(window: wid) }
        guard let (img, bounds) = shot, bounds.width > 0, bounds.height > 0 else { return nil }
        let sx = CGFloat(img.width) / bounds.width
        let sy = CGFloat(img.height) / bounds.height
        let px = (point.x - bounds.minX) * sx
        let py = (point.y - bounds.minY) * sy
        // Generous forbidden-zone box (260x110 px) around the target so off-by-a-few-px taps never hit Share/Post/Discard.
        let cropRect = CGRect(x: px - 130, y: py - 55, width: 260, height: 110)
            .intersection(CGRect(x: 0, y: 0, width: img.width, height: img.height))
        guard !cropRect.isEmpty, let cropped = img.cropping(to: cropRect) else { return nil }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .fast
        req.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: cropped, options: [:])
        try? handler.perform([req])
        let texts = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines) }
        for t in texts {
            if blocked.contains(t.lowercased()) { return t }
        }
        return nil
    }

    /// Clicks like the user's mouse would, sent to that app only, and checks the window reacted.
    /// Tries the element's own press, then a hover-and-click at its spot, then whatever the app
    /// reports at that spot. Some clicks change nothing visible, so that alone isn't an error.
    static func click(item: AXItem?, at point: CGPoint?, name: String, confirmed: Bool = false, ctx: ActionContext) async throws -> String {
        guard item != nil || point != nil else { throw HandsError.message("I didn't know where to click.") }
        // For a mouse click, hover first and let any hover highlight settle, so it isn't mistaken for the
        // click working. (An element pressed directly needs no hover.) One capture then serves both the
        // safety check and the before/after watch.
        let hid = needsHID(ctx)
        let t0 = Date()
        var base: (CGImage, CGRect)?
        if !hid {
            if let point, item == nil { hover(point, ctx: ctx); try await Task.sleep(nanoseconds: 120_000_000) }
            base = try? await ScreenGrabber.image(window: ctx.windowID ?? 0)
        }
        if !confirmed, let blocked = await dangerousClickLabel(item: item, at: point, ctx: ctx, image: base) {
            throw HandsError.message("BLOCKED: refused to click \"\(blocked)\" without explicit confirmation.")
        }
        // Fast path for iPhone Mirroring: iOS has no hover state or AX elements, so skip the ~2s hover/Watch/AX fallback loop.
        if needsHID(ctx), let point {
            try postClick(at: point, count: 1, right: false, ctx: ctx)
            return "clicked \(name)"
        }
        var watch = Watch(before: base, windowID: ctx.windowID ?? 0)
        let t1 = Date()
        defer { NSLog("Hands click %@: ready %.2fs, reacted %.2fs", name, t1.timeIntervalSince(t0), Date().timeIntervalSince(t1)) }
        if let item, press(item) {
            // Most apps react within a frame or two, so look often and return as soon as the window changes.
            // A slow reaction (a page loading, a sheet opening) still gets the full wait before clicking
            // again, so a button that did work is never pressed twice.
            // On a Mac that is far behind, or in an app that didn't answer, no change yet doesn't mean the press
            // failed: wait longer, and leave clicking again to the agent, which gets a fresh look.
            let unanswered = lastPressUnanswered, lag = lag
            if try await watch.changes(near: point, within: 0.9 * lag) { return "clicked \(name)" }
            if unanswered { throw HandsError.message(unansweredNote) }
            if lag > 1 { return "clicked \(name) (\(slowNote))" }
        }
        guard let point else { return "clicked \(name) (nothing on screen changed)" }
        if item != nil {
            // The press changed nothing, so use the mouse: hover, and start the watch again after its highlight.
            hover(point, ctx: ctx)
            try await Task.sleep(nanoseconds: 120_000_000)
            watch = await Watch.start(ctx)
        }
        // The control the agent saw there on its last look. Pressing it directly works in the background
        // in apps that ignore background mouse clicks, so try that before the mouse click.
        let pressable: Set<String> = ["Button", "Link", "CheckBox", "RadioButton", "MenuItem", "MenuButton",
                                      "PopUpButton", "Cell", "Row", "OutlineRow", "Tab", "DisclosureTriangle", "Incrementor"]
        let seen = item != nil ? nil : ctx.items.filter { $0.frame.contains(point) && pressable.contains($0.role) }
            .min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        var pressed: [AXUIElement] = []
        if let seen, ["Button", "Link", "MenuItem", "Tab"].contains(seen.role), press(seen.element, role: seen.role) {
            pressed.append(seen.element)
            let unanswered = lastPressUnanswered, lag = lag
            if try await watch.changes(near: point, within: 0.6 * lag) { return "clicked \(name)" }
            if unanswered { throw HandsError.message(unansweredNote) }
            if lag > 1 { return "clicked \(name) (\(slowNote))" }
        }
        try postClick(at: point, count: 1, right: false, ctx: ctx)
        if try await watch.changes(near: point, within: 0.35) { return "clicked \(name)" }
        if item == nil {
            // The control the agent saw there on its last look, else whatever the app reports there now.
            // Apps can lag a moment behind a change (a button fading in after a scroll), so ask twice.
            var tries: [() -> (AXUIElement, String)?] = []
            if let seen { tries.append { (seen.element, seen.role) } }
            tries.append { element(at: point, ctx: ctx) }
            tries.append { element(at: point, ctx: ctx).flatMap { pressable.contains($0.1) ? $0 : nil } }
            for (i, next) in tries.enumerated() {
                if i == tries.count - 1 { try await Task.sleep(nanoseconds: 400_000_000) }
                guard let (el, role) = next(), !pressed.contains(where: { CFEqual($0, el) }) else { continue }
                pressed.append(el)
                guard press(el, role: role) else { continue }
                if try await watch.changes(near: point, within: 0.8) { return "clicked \(name)" }
            }
        }
        return "clicked \(name) (nothing on screen changed)"
    }

    /// Stops the batch: the steps after a click that may not have happened would go wrong.
    private static let unansweredNote = "The app didn't answer in time, so this click may or may not have gone through. Check the window before clicking it again."
    private static let slowNote = "the app took the click but nothing on screen has changed yet; the Mac or the app is slow, so look before clicking it again"

    /// The element the app itself reports under `p`, climbing to the nearest one that can be pressed.
    /// Only if it belongs to the agent's window.
    static func element(at p: CGPoint, ctx: ActionContext) -> (AXUIElement, String)? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(ctx.pid), Float(p.x), Float(p.y), &hit) == .success,
              var el = hit else { return nil }
        if let id = ctx.windowID, let w = AXSnapshot.windowIDOf(element: el), w != id { return nil }
        for _ in 0..<12 {
            let role = (AXSnapshot.string(el, kAXRoleAttribute as String) ?? "").replacingOccurrences(of: "AX", with: "")
            var names: CFArray?
            if AXUIElementCopyActionNames(el, &names) == .success, let list = names as? [String],
               list.contains(kAXPressAction as String) || ["Row", "OutlineRow", "Cell", "Tab"].contains(role) {
                return (el, role)
            }
            guard let parent = AXSnapshot.element(el, kAXParentAttribute as String) else { break }
            el = parent
        }
        return nil
    }

    // MARK: Scrolling

    /// Swipes the mirrored iPhone and closes the gesture, so the page never stays locked.
    private static func mirrorSwipe(dy: Double, dx: Double, at p: CGPoint, ctx: ActionContext) throws -> String {
        // iOS follows one axis at a time, so send the larger one.
        let vertical = abs(dy) >= abs(dx)
        var finished = true
        try withContinuityHID(at: p, needsFocus: true, requireFrontmost: true, moveDelayMicros: 150_000, ctx: ctx) { hid in
            finished = MirrorSwipe.post(dy: vertical ? dy : 0, dx: vertical ? 0 : dx, at: p, source: hid)
        }
        guard finished else { throw HandsError.message("Stopped part-way through the swipe because the user came back to their Mac. Look again before going on.") }
        return "scrolled \(vertical ? (dy > 0 ? "down" : "up") : (dx > 0 ? "right" : "left"))"
    }

    /// Scrolls whatever is under `p`, the way the user's scroll wheel would, and checks it moved.
    /// Tries wheel clicks sent to that app, then the scroll area's own scroll bar through
    /// accessibility, then smooth trackpad-style scrolling, which some apps only follow.
    static func scroll(dy: Double, dx: Double, at p: CGPoint, confirmed: Bool = false, ctx: ActionContext) async throws -> String {
        let vertical = dy != 0
        let amount = vertical ? dy : dx
        let dir = vertical ? (dy > 0 ? "down" : "up") : (dx > 0 ? "right" : "left")
        if isContinuity(ctx.pid) {
            // Safety: never scroll near a forbidden commit button (Share/Post/Delete/Discard).
            if !confirmed, let blocked = await dangerousClickLabel(item: nil, at: p, ctx: ctx) {
                throw HandsError.message("BLOCKED: refused to scroll near \"\(blocked)\" without explicit confirmation.")
            }
            // One "line" is about 60 points of page; the longest swipe is just under a screen and a half.
            func px(_ v: Double) -> Double { max(-1400, min(1400, v * 60)) }
            return try mirrorSwipe(dy: px(dy), dx: px(dx), at: p, ctx: ctx)
        }
        let area = scrollArea(at: p, ctx: ctx)
        let bar = area.flatMap { AXSnapshot.element($0, vertical ? "AXVerticalScrollBar" : "AXHorizontalScrollBar") }
        let barStart = bar.flatMap { AXSnapshot.number($0, kAXValueAttribute as String) }
        hover(p, ctx: ctx)
        try await Task.sleep(nanoseconds: 100_000_000)
        let watch = await Watch.start(ctx)
        let moved = { () async -> Bool in
            if let bar, let s = barStart, let v = AXSnapshot.number(bar, kAXValueAttribute as String), abs(v - s) > 1e-4 { return true }
            return await watch.changed(near: p, radius: 160, anywhere: false)
        }
        NSLog("Hands scroll: area=%@ bar=%@", area == nil ? "none" : "found", barStart.map { String($0) } ?? "none")
        postWheel(dy: dy, dx: dx, at: p, ctx: ctx)
        try await Task.sleep(nanoseconds: 250_000_000)
        if await moved() { NSLog("Hands scroll: wheel"); return "scrolled \(dir)" }
        if let area, let bar, let start = barStart {
            let span = scrollSpan(area, vertical: vertical)
            let step = span > 0 ? amount * 20 / span : amount * 0.03
            let next = max(0, min(1, start + step))
            if next != start, AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next)) == .success {
                try await Task.sleep(nanoseconds: 200_000_000)
                if await moved() { NSLog("Hands scroll: scroll bar"); return "scrolled \(dir)" }
            }
        }
        postSmoothScroll(dy: dy, dx: dx, at: p, ctx: ctx)
        try await Task.sleep(nanoseconds: 300_000_000)
        if await moved() { NSLog("Hands scroll: smooth"); return "scrolled \(dir)" }
        if await reveal(beyond: amount * 20, vertical: vertical, at: p, ctx: ctx) {
            try await Task.sleep(nanoseconds: 300_000_000)
            if await moved() { NSLog("Hands scroll: reveal"); return "scrolled \(dir)" }
        }
        let end = vertical ? (dy > 0 ? "bottom" : "top") : "edge"
        throw HandsError.message("Nothing scrolled there. It may already be at the \(end), or the spot isn't scrollable.")
    }

    /// One wheel click per line, as a mouse sends them.
    static func postWheel(dy: Double, dx: Double, at p: CGPoint, ctx: ActionContext) {
        hover(p, ctx: ctx)
        let rows = min(60, Int(abs(dy).rounded())), cols = min(60, Int(abs(dx).rounded()))
        for i in 0..<max(1, max(rows, cols)) {
            let v: Int32 = i < rows ? (dy > 0 ? -1 : 1) : 0
            let h: Int32 = i < cols ? (dx > 0 ? -1 : 1) : 0
            guard v != 0 || h != 0,
                  let e = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: v, wheel2: h, wheel3: 0) else { continue }
            stamp(e, at: p, ctx: ctx)
            e.postToPid(ctx.pid)
            usleep(10_000)
        }
    }

    /// A smooth, trackpad-style scroll: began, a run of pixel steps, ended.
    static func postSmoothScroll(dy: Double, dx: Double, at p: CGPoint, ctx: ActionContext) {
        let steps = 10
        let sy = -dy * 20 / Double(steps), sx = -dx * 20 / Double(steps)
        for i in 0...(steps + 1) {
            let edge = i == 0 || i == steps + 1
            let phase: Int64 = i == 0 ? 1 : (i == steps + 1 ? 4 : 2)   // began, changed, ended
            guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                  wheel1: edge ? 0 : Int32(sy.rounded()), wheel2: edge ? 0 : Int32(sx.rounded()), wheel3: 0) else { continue }
            e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            stamp(e, at: p, ctx: ctx)
            e.postToPid(ctx.pid)
            usleep(12_000)
        }
    }

    /// The innermost scrollable area under `p` in the agent's window: asked of the app first,
    /// else found by searching the window.
    static func scrollArea(at p: CGPoint, ctx: ActionContext) -> AXUIElement? {
        func scrollable(_ el: AXUIElement) -> Bool {
            AXSnapshot.string(el, kAXRoleAttribute as String) == (kAXScrollAreaRole as String)
                && (AXSnapshot.element(el, "AXVerticalScrollBar") != nil || AXSnapshot.element(el, "AXHorizontalScrollBar") != nil)
        }
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(ctx.pid), Float(p.x), Float(p.y), &hit) == .success,
           var el = hit, ctx.windowID == nil || AXSnapshot.windowIDOf(element: el) == ctx.windowID {
            for _ in 0..<40 {
                if scrollable(el) { return el }
                guard let parent = AXSnapshot.element(el, kAXParentAttribute as String) else { break }
                el = parent
            }
        }
        guard let id = ctx.windowID, let window = AXSnapshot.axWindow(pid: ctx.pid, windowID: id) else { return nil }
        var best: (AXUIElement, CGFloat)?
        var queue = [window], seen = 0
        while !queue.isEmpty, seen < 3000 {
            let el = queue.removeFirst()
            seen += 1
            if scrollable(el), let f = AXSnapshot.windowFrameOf(el), f.contains(p), f.width * f.height < (best?.1 ?? .infinity) {
                best = (el, f.width * f.height)
            }
            queue += AXSnapshot.elements(el, kAXChildrenAttribute as String)
        }
        return best?.0
    }

    /// Scrolls the way web pages and Chromium apps (Chrome, Electron apps) allow from the background.
    /// Their scroll containers aren't exposed, but every element can scroll itself into view, and
    /// elements out of view are listed pinned to the window's edge, one point tall. So: bring the
    /// nearest hidden ones in the scroll direction into view, one after another, until the content
    /// has moved about `distance` points (measured on an element that stays in view).
    static func reveal(beyond distance: Double, vertical: Bool, at p: CGPoint, ctx: ActionContext) async -> Bool {
        guard let id = ctx.windowID, let window = AXSnapshot.axWindow(pid: ctx.pid, windowID: id),
              let win = AXSnapshot.windowFrameOf(window) else { return false }
        let forward = distance > 0
        func inLine(_ f: CGRect) -> Bool { vertical ? (f.minX <= p.x && f.maxX >= p.x) : (f.minY <= p.y && f.maxY >= p.y) }
        func thin(_ f: CGRect) -> Bool { (vertical ? f.height : f.width) <= 1.5 }
        func hidden(_ f: CGRect) -> Bool {
            guard thin(f) else { return false }
            if vertical { return forward ? f.minY >= win.maxY - 1.5 : f.maxY <= win.minY + 1.5 }
            return forward ? f.minX >= win.maxX - 1.5 : f.maxX <= win.minX + 1.5
        }
        // Leaves in document order, in line with the spot.
        var leaves: [(AXUIElement, CGRect)] = []
        var stack = [window], seen = 0
        while let el = stack.popLast(), seen < 6000 {
            seen += 1
            let kids = AXSnapshot.elements(el, kAXChildrenAttribute as String)
            if kids.isEmpty, let f = AXSnapshot.windowFrameOf(el), inLine(f) { leaves.append((el, f)) }
            stack += kids.reversed()
        }
        var targets = leaves.filter { hidden($0.1) }.map(\.0)
        if !forward { targets.reverse() }                      // nearest first
        // Measure on everything in view: fixed headers don't move, the scrolled content does.
        let refs = leaves.filter { !thin($0.1) && win.contains($0.1) }.prefix(40).map { ($0.0, $0.1) }
        // Safari lists content clipped by a scrolling box at its full size, so nothing looks hidden.
        if targets.isEmpty { return await revealSiblings(beyond: distance, vertical: vertical, at: p, ctx: ctx) }
        guard !targets.isEmpty, !refs.isEmpty else { return false }
        let pos = { (f: CGRect) -> Double in Double(vertical ? f.minY : f.minX) }
        func movedSoFar() -> Double {
            refs.map { el, start in
                guard let f = AXSnapshot.windowFrameOf(el), !thin(f) else { return Double.infinity }   // scrolled out of view
                return abs(pos(f) - pos(start))
            }.max() ?? 0
        }
        // Nearest first, then step outward until far enough. (Apps may bring an element further in
        // than strictly needed, so one step can already cover the distance.)
        var index = 0
        for _ in 0..<24 where index < targets.count {
            AXUIElementPerformAction(targets[index], "AXScrollToVisible" as CFString)
            try? await Task.sleep(nanoseconds: 90_000_000)
            if movedSoFar() >= abs(distance) * 0.8 { break }
            index += 1
        }
        return movedSoFar() > 0
    }

    /// For pages (Safari's) that list a scrolling box's content at full size without saying what's
    /// clipped: take the item under the spot and its neighbours in the same list, and bring into view
    /// the first neighbour at least `distance` beyond the spot, then the next, until the item under
    /// the spot has moved about that far. A neighbour already in view moves nothing, so the
    /// movement check decides; a box that can't scroll further simply doesn't move.
    static func revealSiblings(beyond distance: Double, vertical: Bool, at p: CGPoint, ctx: ActionContext) async -> Bool {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(ctx.pid), Float(p.x), Float(p.y), &hit) == .success,
              var el = hit, ctx.windowID == nil || AXSnapshot.windowIDOf(element: el) == ctx.windowID else { return false }
        let forward = distance > 0
        let pos = { (f: CGRect) -> Double in Double(vertical ? f.minY : f.minX) }
        let at = Double(vertical ? p.y : p.x)
        func inLine(_ f: CGRect) -> Bool { vertical ? (f.minX <= p.x && f.maxX >= p.x) : (f.minY <= p.y && f.maxY >= p.y) }
        for _ in 0..<8 {
            guard let parent = AXSnapshot.element(el, kAXParentAttribute as String) else { return false }
            let kids = AXSnapshot.elements(parent, kAXChildrenAttribute as String)
                .compactMap { k in AXSnapshot.windowFrameOf(k).map { (k, $0) } }
                .filter { inLine($0.1) }
            // Chrome lists clipped items squashed flat against the box's edge; any flat one ahead is hidden.
            func thin(_ f: CGRect) -> Bool { (vertical ? f.height : f.width) <= 1.5 }
            var beyond = kids.enumerated().filter { _, k in
                thin(k.1) ? (forward ? pos(k.1) > at : pos(k.1) < at) : (forward ? pos(k.1) >= at + distance : pos(k.1) <= at + distance)
            }
            .sorted { a, b in pos(a.1.1) != pos(b.1.1) ? (forward ? pos(a.1.1) < pos(b.1.1) : pos(a.1.1) > pos(b.1.1))
                                                     : (forward ? a.0 < b.0 : a.0 > b.0) }
            .map(\.1)
            if beyond.isEmpty, kids.count < 3 { el = parent; continue }
            if thin(AXSnapshot.windowFrameOf(el) ?? .zero) { return false }
            guard let start = AXSnapshot.windowFrameOf(el), !beyond.isEmpty else { return false }
            let moved = { abs(pos(AXSnapshot.windowFrameOf(el) ?? start) - pos(start)) }
            for _ in 0..<12 where !beyond.isEmpty {
                AXUIElementPerformAction(beyond.removeFirst().0, "AXScrollToVisible" as CFString)
                try? await Task.sleep(nanoseconds: 120_000_000)
                if moved() >= abs(distance) * 0.6 { break }
            }
            return moved() > 0
        }
        return false
    }

    /// How far a scroll area's content can move, in points (content length minus what's visible), or 0 if unknown.
    private static func scrollSpan(_ area: AXUIElement, vertical: Bool) -> Double {
        guard let visible = AXSnapshot.windowFrameOf(area),
              let content = AXSnapshot.elements(area, "AXContents").compactMap(AXSnapshot.windowFrameOf).first else { return 0 }
        return Double(vertical ? content.height - visible.height : content.width - visible.width)
    }

    /// Sets a slider and confirms it took. Pages often accept a new value without applying it, so
    /// fall back to stepping it with increase/decrease until it reaches the target.
    /// Returns the value reached, or nil if the slider wouldn't move.
    static func setSlider(_ el: AXUIElement, to target: Double) async throws -> Double? {
        let read = { AXSnapshot.number(el, kAXValueAttribute as String) }
        guard let start = read() else { return nil }
        AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, target as CFNumber)
        try await Task.sleep(nanoseconds: 150_000_000)
        if let v = read(), abs(v - target) < abs(start - target) * 0.5 + 1e-9, v != start { return v }
        let up = target > start
        var last = start
        for _ in 0..<400 {
            AXUIElementPerformAction(el, (up ? kAXIncrementAction : kAXDecrementAction) as CFString)
            guard let v = read() else { break }
            if v == last { try await Task.sleep(nanoseconds: 20_000_000); if read() == last { break } }
            last = read() ?? v
            if up ? last >= target : last <= target { break }
        }
        return last != start ? last : nil
    }

    /// For a slider-like element, the value that puts its thumb at `p`; nil for anything else.
    static func sliderValue(_ item: AXItem, at p: CGPoint) -> NSNumber? {
        guard ["Slider", "ScrollBar", "ValueIndicator", "Incrementor"].contains(item.role),
              let lo = AXSnapshot.number(item.element, kAXMinValueAttribute as String),
              let hi = AXSnapshot.number(item.element, kAXMaxValueAttribute as String), hi > lo else { return nil }
        let f = item.frame
        let vertical = f.height > f.width
        let k = vertical ? 1 - (p.y - f.minY) / f.height : (p.x - f.minX) / f.width
        return NSNumber(value: lo + (hi - lo) * Double(max(0, min(1, k))))
    }

    /// Press, move in small steps, release: sent to the app alone, so the real pointer stays put.
    /// Apps that only accept drags from the real mouse may ignore it.
    static func postDrag(from a: CGPoint, to b: CGPoint, ctx: ActionContext) throws {
        if isContinuity(ctx.pid) {
            try withContinuityHID(at: a, needsFocus: true, requireFrontmost: true, ctx: ctx) { hid in
                func post(_ type: CGEventType, _ p: CGPoint) {
                    CGWarpMouseCursorPosition(p)
                    guard let e = CGEvent(mouseEventSource: hid, mouseType: type, mouseCursorPosition: p, mouseButton: .left) else { return }
                    e.setIntegerValueField(.mouseEventClickState, value: 1)
                    e.post(tap: .cghidEventTap)
                }
                post(.leftMouseDown, a)
                usleep(60_000)
                let steps = 18
                for i in 1...steps {
                    let k = CGFloat(i) / CGFloat(steps)
                    post(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k))
                    usleep(14_000)
                }
                usleep(40_000)
                post(.leftMouseUp, b)
            }
            return
        }
        func post(_ type: CGEventType, _ p: CGPoint) {
            guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: .left) else { return }
            e.setIntegerValueField(.mouseEventClickState, value: 1)
            stamp(e, at: p, ctx: ctx)
            e.postToPid(ctx.pid)
        }
        // Hover first, as a real pointer would, so the view under it is ready for the press.
        post(.mouseMoved, a)
        usleep(40_000)
        post(.leftMouseDown, a)
        usleep(60_000)
        let steps = 18
        for i in 1...steps {
            let k = CGFloat(i) / CGFloat(steps)
            post(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k))
            usleep(14_000)
        }
        usleep(40_000)
        post(.leftMouseUp, b)
    }

    private static let keyCodes: [String: CGKeyCode] = {
        var map: [String: CGKeyCode] = [
            "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51,
            "escape": 53, "esc": 53, "left": 123, "right": 124, "down": 125, "up": 126,
            "home": 115, "end": 119, "pageup": 116, "pagedown": 121, "forwarddelete": 117,
            "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
            "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
            "-": 27, "=": 24, "[": 33, "]": 30, ";": 41, "'": 39, ",": 43, ".": 47, "/": 44, "\\": 42, "`": 50,
        ]
        let letters: [(String, CGKeyCode)] = [
            ("a", 0), ("s", 1), ("d", 2), ("f", 3), ("h", 4), ("g", 5), ("z", 6), ("x", 7), ("c", 8), ("v", 9),
            ("b", 11), ("q", 12), ("w", 13), ("e", 14), ("r", 15), ("y", 16), ("t", 17), ("o", 31), ("u", 32),
            ("i", 34), ("p", 35), ("l", 37), ("j", 38), ("k", 40), ("n", 45), ("m", 46),
            ("1", 18), ("2", 19), ("3", 20), ("4", 21), ("5", 23), ("6", 22), ("7", 26), ("8", 28), ("9", 25), ("0", 29),
        ]
        for (k, v) in letters { map[k] = v }
        return map
    }()

    // MARK: Apps

    /// Opens an app without bringing it in front of the user's work.
    static func openApp(named name: String) async throws -> NSRunningApplication {
        let fm = FileManager.default
        let dirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                    "/System/Library/CoreServices", "\(NSHomeDirectory())/Applications", "/Applications/Utilities"]
        for dir in dirs {
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name).app")
            guard fm.fileExists(atPath: url.path) else { continue }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            return try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        }
        throw HandsError.message("I couldn't find an app called \(name).")
    }
}

/// Makes a window its app's key window (the one its keystrokes go to) without raising it, activating the
/// app or switching desktops, by sending that app alone the records the window server sends when a window
/// is clicked. This is what yabai does to focus a window without raising it (`window_manager_make_key_window`),
/// minus its `_SLPSSetFrontProcessWithOptions` call: that one makes the app the front app and slides the
/// screen to its desktop, so it is never looked up or called here. Nothing is sent to the user's own app,
/// and the window server's idea of which app is in front doesn't change, so their keys keep going to them.
/// The calls are private, so each is looked up when first needed; if one is missing, `makeKey` returns nil
/// and the caller does what it did before.
@MainActor
enum KeyWindowPrimer {
    /// What was changed, so it can be put back.
    struct Primed {
        let pid: pid_t
        fileprivate let psn: [UInt32]
        let window: CGWindowID
        let previous: CGWindowID?
        /// The app was also told it is active (it isn't, as far as macOS and the user are concerned).
        let activated: Bool
    }

    /// Set when the front app changed under the primer: it isn't used again until Hands restarts.
    static var distrusted = false

    private typealias PostRecord = @convention(c) (UnsafeRawPointer, UnsafePointer<UInt8>) -> Int32
    private typealias PSNForPID = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias WindowOwner = @convention(c) (Int32, UInt32, UnsafeMutablePointer<Int32>) -> Int32
    private typealias ConnectionPSN = @convention(c) (Int32, UnsafeMutableRawPointer) -> Int32

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        // SkyLight is the window server's client library; opening it by path makes its symbols findable.
        _ = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_GLOBAL)
        guard let found = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }   // RTLD_DEFAULT
        return unsafeBitCast(found, to: type)
    }

    private static let post = symbol("SLPSPostEventRecordTo", as: PostRecord.self)
    private static let psnForPID = symbol("GetProcessForPID", as: PSNForPID.self)
    private static let mainConnection = symbol("SLSMainConnectionID", as: MainConnection.self)
    private static let windowOwner = symbol("SLSGetWindowOwner", as: WindowOwner.self)
    private static let connectionPSN = symbol("SLSGetConnectionPSN", as: ConnectionPSN.self)

    /// Whether this macOS still has the calls the primer needs.
    static var available: Bool {
        post != nil && (psnForPID != nil || (mainConnection != nil && windowOwner != nil && connectionPSN != nil))
    }

    /// The app's process serial number (two 32-bit halves), which the window server addresses apps by.
    private static func serial(pid: pid_t, windowID: CGWindowID) -> [UInt32]? {
        var psn: [UInt32] = [0, 0]
        if let ask = psnForPID, psn.withUnsafeMutableBytes({ ask(pid, $0.baseAddress!) }) == 0, psn != [0, 0] { return psn }
        // The older call is deprecated; the window server can also say who owns the window.
        if let main = mainConnection, let ownerOf = windowOwner, let serialOf = connectionPSN {
            var owner: Int32 = 0
            if ownerOf(main(), windowID, &owner) == 0, owner != 0,
               psn.withUnsafeMutableBytes({ serialOf(owner, $0.baseAddress!) }) == 0, psn != [0, 0] { return psn }
        }
        return nil
    }

    /// One event record, laid out as yabai, alt-tab and Cua's driver send it: its length at 0x04, the event type
    /// at 0x08 and the window at 0x3c. Types 1 and 2 are the press and release of a click that only makes the
    /// window key (0x3a = 0x10), placed far off any screen so no control can take it for a click. Type 13 tells
    /// the app that this window became active (0x8a = 1) or stopped being active (0x8a = 2).
    private static func record(_ type: UInt8, window: CGWindowID, state: UInt8 = 0) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 0x100)   // 0xf8 used; newer window servers read a little past it
        func put<T>(_ value: T, at offset: Int) {
            withUnsafeBytes(of: value) { for (i, byte) in $0.enumerated() { bytes[offset + i] = byte } }
        }
        bytes[0x04] = 0xf8
        bytes[0x08] = type
        put(window.littleEndian, at: 0x3c)
        if type == 0x0d {
            bytes[0x8a] = state
        } else {
            bytes[0x3a] = 0x10
            let far = Double(-1_000_000).bitPattern.littleEndian
            for offset in [0x10, 0x18, 0x20, 0x28] { put(far, at: offset) }
        }
        return bytes
    }

    @discardableResult private static func send(_ bytes: [UInt8], to psn: [UInt32]) -> Bool {
        guard let post = post else { return false }
        let result: Int32 = psn.withUnsafeBytes { serial in
            bytes.withUnsafeBufferPointer { post(serial.baseAddress!, $0.baseAddress!) }
        }
        return result == 0
    }

    /// The press and release that make `window` key.
    @discardableResult private static func click(_ window: CGWindowID, _ psn: [UInt32]) -> Bool {
        send(record(0x01, window: window), to: psn) && send(record(0x02, window: window), to: psn)
    }

    /// Makes `windowID` the key window of app `pid`. `previous` is the app's key window now, to hand back to;
    /// `isKey` says whether the app reports the window as its focused one. Tries the least first: the click
    /// records alone, then, if the app doesn't follow, also telling the app that the window became active,
    /// which is what an app that is in the background needs to hear before it moves its key window.
    /// `activate` asks for that from the start (menus only offer window commands to an app that thinks it is active).
    /// Returns nil, with everything put back, if the window didn't become key.
    static func makeKey(pid: pid_t, windowID: CGWindowID, previous: CGWindowID?, activate: Bool = false, isKey: () -> Bool) -> Primed? {
        guard !distrusted, available, let psn = serial(pid: pid, windowID: windowID) else { return nil }
        func settled(within ms: Int) -> Bool {
            for _ in 0..<max(1, ms / 30) { usleep(30_000); if isKey() { return true } }
            return false
        }
        if !activate {
            guard click(windowID, psn) else { return nil }
            if settled(within: 150) { return Primed(pid: pid, psn: psn, window: windowID, previous: previous, activated: false) }
        }
        if let previous, previous != windowID {
            send(record(0x0d, window: previous, state: 2), to: psn)
            // Some apps are confused when both arrive at once (yabai waits the same 40 ms).
            usleep(40_000)
        }
        guard send(record(0x0d, window: windowID, state: 1), to: psn) else { return nil }
        usleep(40_000)
        click(windowID, psn)
        let primed = Primed(pid: pid, psn: psn, window: windowID, previous: previous, activated: true)
        if settled(within: 360) { return primed }
        handBack(primed)
        return nil
    }

    /// Puts the app back: no longer told it is active, and its earlier key window key again.
    static func handBack(_ p: Primed) {
        // If the user has switched to that app themselves meanwhile, it really is active now: leave it be.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier != p.pid else { return }
        let back = p.previous.flatMap { $0 != p.window && Windows.find($0) != nil ? $0 : nil }
        guard p.activated else {
            if let back { click(back, p.psn) }
            return
        }
        send(record(0x0d, window: p.window, state: 2), to: p.psn)
        guard let back else { return }
        // The same way round as coming: the earlier window becomes active and key, then the app is told it is
        // in the background again, which it has been all along.
        usleep(40_000)
        send(record(0x0d, window: back, state: 1), to: p.psn)
        usleep(40_000)
        click(back, p.psn)
        usleep(60_000)
        send(record(0x0d, window: back, state: 2), to: p.psn)
    }
}

/// Per-step audit log (`~/Library/Application Support/Hands/actions.jsonl`) recording every action,
/// global point, before/after screenshot paths, dry-run flag, Accessibility trust, and outcome.
enum ActionLog {
    static var fileURL: URL { Config.supportDir.appendingPathComponent("actions.jsonl") }
    private static let iso = ISO8601DateFormatter()

    static func append(
        action: Action,
        app: String?,
        windowID: CGWindowID?,
        point: CGPoint?,
        beforeShot: String?,
        afterShot: String?,
        dryRun: Bool,
        result: String?,
        error: String?
    ) {
        var entry: [String: Any] = [
            "ts": iso.string(from: Date()),
            "action": action.type,
            "dry_run": dryRun,
            "trusted": AXIsProcessTrusted(),
        ]
        if let app, !app.isEmpty { entry["app"] = app }
        if let windowID { entry["window_id"] = Int(windowID) }
        if let point {
            entry["global_x"] = Int(point.x.rounded())
            entry["global_y"] = Int(point.y.rounded())
        }
        if let beforeShot, !beforeShot.isEmpty { entry["before_shot"] = beforeShot }
        if let afterShot, !afterShot.isEmpty { entry["after_shot"] = afterShot }
        if let result, !result.isEmpty { entry["result"] = result }
        if let error, !error.isEmpty { entry["error"] = error }
        guard var data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        let url = fileURL
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: data)
            chmod(url.path, 0o600)
            return
        }
        if let fh = try? FileHandle(forWritingTo: url) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
        }
    }
}

