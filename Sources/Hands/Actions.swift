import AppKit
import ApplicationServices
import Vision

/// One step Claude asked Hands to perform. Coordinates are screenshot pixels.
struct Action: Codable {
    var type: String          // click | double_click | right_click | type | set_value | key | menu | scroll | open_app | use_window | wait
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
/// events straight to the target app. The user's own mouse pointer and keyboard focus
/// are never moved, so he can keep working while agents run.
/// Hard limit that holds whatever the model says: never types into password fields.
@MainActor
enum ActionRunner {
    private static let source = CGEventSource(stateID: .privateState)

    /// iPhone Mirroring (`com.apple.ScreenContinuity`) ignores background `postToPid` events and
    /// only forwards HID-tap events when its window is active and the cursor is over it.
    static func isContinuity(_ pid: pid_t) -> Bool {
        NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.ScreenContinuity"
    }

    /// Activates an app reliably from a background `.accessory` process on macOS 14+
    /// without blocking the main thread.
    private static func bringToFront(_ app: NSRunningApplication) {
        if let url = app.bundleURL {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg, completionHandler: nil)
        }
        app.activate(options: .activateAllWindows)
    }

    /// Runs HID-tap events for iPhone Mirroring, raising it above covering windows, warping the pointer
    /// onto the target, and restoring the user's cursor and previous frontmost app immediately afterwards.
    private static func withContinuityHID(at point: CGPoint? = nil, needsFocus: Bool = false, ctx: ActionContext, _ body: (CGEventSource?) -> Void) {
        let prevMouse = CGEvent(source: nil)?.location
        let prevApp = NSWorkspace.shared.frontmostApplication
        var activated = false
        if needsFocus, let app = NSRunningApplication(processIdentifier: ctx.pid) {
            let wasOffScreen = ctx.windowID.flatMap { Windows.find($0)?.onScreen } == false
            if let wid = ctx.windowID, let axWin = AXSnapshot.axWindow(pid: ctx.pid, windowID: wid) {
                AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(axWin, kAXMainAttribute as CFString, kCFBooleanTrue)
            }
            if !app.isActive {
                bringToFront(app)
                activated = true
            }
            if wasOffScreen, let wid = ctx.windowID {
                // Wait for macOS Space-switch animation to finish before posting HID events.
                for _ in 0..<25 {
                    usleep(30_000)
                    if Windows.find(wid)?.onScreen == true { break }
                }
                usleep(100_000)
            } else {
                usleep(85_000)
            }
        }
        let hid = CGEventSource(stateID: .hidSystemState)
        if let point {
            CGWarpMouseCursorPosition(point)
            CGAssociateMouseAndMouseCursorPosition(1)
            if let mv = CGEvent(mouseEventSource: hid, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
                mv.post(tap: .cghidEventTap)
            }
            usleep(25_000)
        }
        body(hid)
        if let prevMouse {
            usleep(15_000)
            CGWarpMouseCursorPosition(prevMouse)
            CGAssociateMouseAndMouseCursorPosition(1)
        }
        if activated, let prevApp, prevApp.processIdentifier != ctx.pid {
            usleep(15_000)
            bringToFront(prevApp)
        }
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
    static func perform(_ action: Action, in ctx: ActionContext) async throws -> String {
        let item = action.element.flatMap { id in ctx.items.first { $0.id == id } }
        let point = target(of: action, in: ctx)
        let name = item.map { "\"\($0.title.isEmpty ? $0.role : $0.title)\"" } ?? "a spot"
        switch action.type {
        case "click":
            return try await click(item: item, at: point, name: name, confirmed: action.confirmed == true, ctx: ctx)
        case "drag":
            guard let from = point, let to = dragTarget(of: action, in: ctx) else {
                throw HandsError.message("A drag needs a start (element or x,y) and an end (to or x2,y2).")
            }
            // A slider (or anything with a range) is set directly: reliable, and works in the background.
            if let item, let v = sliderValue(item, at: to) {
                if let reached = try await setSlider(item.element, to: v.doubleValue) {
                    return "moved \(name) to \(String(format: "%.3g", reached))"
                }
            }
            // Otherwise send the drag to the app, then check the window actually changed where it
            // was picked up or dropped. Many apps only take drags from the real mouse.
            let before = try? await ScreenGrabber.image(window: ctx.windowID ?? 0)
            postDrag(from: from, to: to, ctx: ctx)
            try await Task.sleep(nanoseconds: 350_000_000)
            if let before, let after = try? await ScreenGrabber.image(window: ctx.windowID ?? 0),
               ScreenGrabber.change(before, after, around: from) < 0.002, ScreenGrabber.change(before, after, around: to) < 0.002 {
                throw HandsError.message("The app ignored the drag from the background (nothing moved). It may only accept drags from the real mouse.")
            }
            let dest = action.to.flatMap { id in ctx.items.first { $0.id == id } }.map { "\"\($0.title.isEmpty ? $0.role : $0.title)\"" } ?? "a spot"
            return "dragged \(name) to \(dest)"
        case "double_click":
            guard let point else { throw HandsError.message("I didn't know where to double-click.") }
            postClick(at: point, count: 2, right: false, ctx: ctx)
            return "double-clicked \(name)"
        case "right_click":
            if let item, AXUIElementPerformAction(item.element, kAXShowMenuAction as CFString) == .success { return "opened the menu on \(name)" }
            guard let point else { throw HandsError.message("I didn't know where to right-click.") }
            postClick(at: point, count: 1, right: true, ctx: ctx)
            return "right-clicked \(name)"
        case "type":
            let text = action.text ?? ""
            try typeText(text, into: item?.element, at: item == nil ? point : nil, ctx: ctx)
            return "typed \"\(text.prefix(60))\""
        case "set_value":
            guard let item else { throw HandsError.message("I need a field to set.") }
            if isSecure(item.element) { throw HandsError.message("That's a password field. Please type it yourself.") }
            try replaceText(action.text ?? "", in: item.element, ctx: ctx)
            return "set \(name) to \"\((action.text ?? "").prefix(60))\""
        case "key":
            let combo = action.keys ?? ""
            if isContinuity(ctx.pid) {
                try pressKeys(combo, pid: ctx.pid)
                return "pressed \(combo)"
            }
            // A shortcut that belongs to a menu command (cmd+w, cmd+s…) is that command: run it the way
            // menu commands are run, since the key alone does nothing while the app is in the background.
            if item == nil, let hit = menuItem(forKeys: combo, pid: ctx.pid) {
                return try runMenuItem(hit, ctx: ctx) + " (\(combo))"
            }
            // With an element, the key goes to that field; otherwise to whatever has focus in the agent's window.
            try withKeyboard(ctx, focusing: item?.element) { try pressKeys(combo, pid: ctx.pid) }
            return "pressed \(combo)"
        case "menu":
            let path = action.text ?? ""
            do { return try runMenuItem(try menuItem(path: path, pid: ctx.pid), ctx: ctx) }
            catch {
                // Window commands work even when an app names or places them differently.
                let last = path.split(separator: ">").last.map(String.init) ?? path
                if let done = windowCommand(last.trimmingCharacters(in: .whitespaces), ctx: ctx) { return done }
                throw error
            }
        case "scroll":
            let dx = action.dx ?? 0
            let dy = action.dy ?? (dx == 0 ? 3 : 0)
            return try await scroll(dy: dy, dx: dx, at: point ?? CGPoint(x: ctx.shot.bounds.midX, y: ctx.shot.bounds.midY), ctx: ctx)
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
        if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success { return true }
        if ["Row", "OutlineRow", "Cell", "Tab"].contains(role),
           AXUIElementSetAttributeValue(el, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success { return true }
        if AXUIElementPerformAction(el, kAXPickAction as CFString) == .success { return true }
        return AXUIElementPerformAction(el, kAXConfirmAction as CFString) == .success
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
        let app = NSRunningApplication(processIdentifier: ctx.pid)?.localizedName ?? "the app"
        throw HandsError.message("\(hit.title) is greyed out while \(app) is in the background (it needs the app in front), so I didn't do it. Use a button in the window, or ask the user to bring \(app) forward.")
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

    /// Types into a field without taking keyboard focus from the user: inserts through
    /// accessibility when the field allows it, else sends keystrokes to that app only.
    static func typeText(_ text: String, into element: AXUIElement?, at point: CGPoint?, ctx: ActionContext) throws {
        if isContinuity(ctx.pid) {
            // Click (if point given) and type inside ONE activation block so focus never ping-pongs.
            withContinuityHID(at: point, needsFocus: true, ctx: ctx) { hid in
                if let point {
                    for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                        guard let e = CGEvent(mouseEventSource: hid, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else { continue }
                        e.setIntegerValueField(.mouseEventClickState, value: 1)
                        e.post(tap: .cghidEventTap)
                        usleep(type == .leftMouseDown ? 55_000 : 120_000)
                    }
                }
                // Send line by line (real Return key for newlines) so iOS UITextView never drops characters after \n.
                let lines = text.components(separatedBy: "\n")
                for (li, line) in lines.enumerated() {
                    if li > 0 {
                        for keyDown in [true, false] {
                            CGEvent(keyboardEventSource: hid, virtualKey: 36, keyDown: keyDown)?.post(tap: .cghidEventTap)
                            usleep(20_000)
                        }
                        usleep(45_000)
                    }
                    let utf16 = Array(line.utf16)
                    var index = 0
                    while index < utf16.count {
                        let chunk = Array(utf16[index..<min(index + 4, utf16.count)])
                        for keyDown in [true, false] {
                            let e = CGEvent(keyboardEventSource: hid, virtualKey: 0, keyDown: keyDown)
                            chunk.withUnsafeBufferPointer { e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: $0.baseAddress) }
                            e?.post(tap: .cghidEventTap)
                        }
                        usleep(24_000)
                        index += 4
                    }
                }
            }
            return
        }
        if element == nil, let point { postClick(at: point, count: 1, right: false, ctx: ctx); usleep(150_000) }
        var target = element
        if target == nil {
            // The app's focused field may be in another of its windows; only use it when it's in ours.
            let focused = AXSnapshot.focusedElement(pid: ctx.pid)
            if let focused, inTargetWindow(AXSnapshot.windowFrame(of: focused), ctx) { target = focused }
            else { throw HandsError.message("The text box in that window isn't focused, so typing could land in another window. Give an element to type into.") }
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
            if insert == .success, applied() { return }
            // 2. Fields that only take a whole value: set it, but only when that can't duplicate anything.
            if insert != .success, before.isEmpty,
               AXUIElementSetAttributeValue(target, kAXValueAttribute as CFString, text as CFString) == .success, applied() { return }
        }
        try withKeyboard(ctx, focusing: target) {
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
    }

    /// Replaces a field's whole contents. Native fields take a new value directly; web editors
    /// get their text selected through accessibility, deleted, and the new text typed paragraph by paragraph.
    static func replaceText(_ text: String, in el: AXUIElement, ctx: ActionContext) throws {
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
            if !p.isEmpty { try typeText(p, into: el, at: nil, ctx: ctx) }
        }
    }

    /// Keystrokes go to an app's main window. If the agent's window isn't it, quietly make it the main
    /// window (the app stays behind the user's work, nothing comes forward), send the keys to that app
    /// alone, then hand the main window back. Refuses if the keys could land anywhere else.
    static func withKeyboard(_ ctx: ActionContext, focusing target: AXUIElement?, _ body: () throws -> Void) throws {
        var restore: AXUIElement?
        let mismatch = !inTargetWindow(AXSnapshot.focusedWindowFrame(pid: ctx.pid), ctx)
        // Never move focus inside the app the user is working in: that would change their screen.
        if mismatch, NSRunningApplication(processIdentifier: ctx.pid)?.isActive == true {
            throw HandsError.message("You're using that app in another window right now, so I'll wait rather than take its focus.")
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

    static func pressKeys(_ combo: String, pid: pid_t) throws {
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
        if isContinuity(pid) {
            let dummyCtx = ActionContext(pid: pid, windowID: nil, shot: Shot(url: URL(fileURLWithPath: "/dev/null"), pixelSize: .zero, bounds: .zero), items: [])
            withContinuityHID(needsFocus: true, ctx: dummyCtx) { hid in
                if flags.contains(.maskCommand) {
                    CGEvent(keyboardEventSource: hid, virtualKey: 55, keyDown: true)?.post(tap: .cghidEventTap)
                    usleep(25_000)
                }
                for keyDown in [true, false] {
                    let e = CGEvent(keyboardEventSource: hid, virtualKey: keyCode, keyDown: keyDown)
                    e?.flags = flags
                    e?.post(tap: .cghidEventTap)
                    usleep(35_000)
                }
                if flags.contains(.maskCommand) {
                    CGEvent(keyboardEventSource: hid, virtualKey: 55, keyDown: false)?.post(tap: .cghidEventTap)
                    usleep(25_000)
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
    static func postClick(at point: CGPoint, count: Int, right: Bool, ctx: ActionContext) {
        let down: CGEventType = right ? .rightMouseDown : .leftMouseDown
        let up: CGEventType = right ? .rightMouseUp : .leftMouseUp
        let button: CGMouseButton = right ? .right : .left
        if isContinuity(ctx.pid) {
            withContinuityHID(at: point, needsFocus: true, ctx: ctx) { hid in
                for clickNumber in 1...max(1, count) {
                    for type in [down, up] {
                        guard let e = CGEvent(mouseEventSource: hid, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { continue }
                        e.setIntegerValueField(.mouseEventClickState, value: Int64(clickNumber))
                        e.post(tap: .cghidEventTap)
                        usleep(type == down ? 40_000 : 45_000)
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
    }

    /// Exact button labels that publish, send, delete, or spend money — blocked unless `confirmed == true`.
    private static let blockedExactLabels: Set<String> = [
        "share", "post", "publish", "send", "delete", "pay", "buy", "purchase",
        "share now", "share reel", "share trial", "post now", "delete draft",
        "confirm order", "place order", "submit order",
    ]

    /// Checks whether a button label (from AX or on-device Vision OCR of the live window right under `point`)
    /// is a protected publish/send/delete/pay action.
    static func dangerousClickLabel(item: AXItem?, at point: CGPoint?, ctx: ActionContext) async -> String? {
        if let title = item?.title.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            if blockedExactLabels.contains(title.lowercased()) { return title }
        }
        guard let point, let wid = ctx.windowID,
              let (img, bounds) = try? await ScreenGrabber.image(window: wid),
              bounds.width > 0, bounds.height > 0 else { return nil }
        let sx = CGFloat(img.width) / bounds.width
        let sy = CGFloat(img.height) / bounds.height
        let px = (point.x - bounds.minX) * sx
        let py = (point.y - bounds.minY) * sy
        let cropRect = CGRect(x: px - 110, y: py - 45, width: 220, height: 90)
            .intersection(CGRect(x: 0, y: 0, width: img.width, height: img.height))
        guard !cropRect.isEmpty, let cropped = img.cropping(to: cropRect) else { return nil }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .fast
        req.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: cropped, options: [:])
        try? handler.perform([req])
        let texts = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines) }
        for t in texts {
            if blockedExactLabels.contains(t.lowercased()) { return t }
        }
        return nil
    }

    /// Clicks like the user's mouse would, sent to that app only, and checks the window reacted.
    /// Tries the element's own press, then a hover-and-click at its spot, then whatever the app
    /// reports at that spot. Some clicks change nothing visible, so that alone isn't an error.
    static func click(item: AXItem?, at point: CGPoint?, name: String, confirmed: Bool = false, ctx: ActionContext) async throws -> String {
        guard item != nil || point != nil else { throw HandsError.message("I didn't know where to click.") }
        if !confirmed, let blocked = await dangerousClickLabel(item: item, at: point, ctx: ctx) {
            throw HandsError.message("BLOCKED: refused to click \"\(blocked)\" without explicit confirmation.")
        }
        // Fast path for iPhone Mirroring: iOS has no hover state or AX elements, so skip the ~2s hover/Watch/AX fallback loop.
        if isContinuity(ctx.pid), let point {
            postClick(at: point, count: 1, right: false, ctx: ctx)
            return "clicked \(name)"
        }
        // Hover first and let any hover highlight settle, so it isn't mistaken for the click working.
        if let point { hover(point, ctx: ctx); try await Task.sleep(nanoseconds: 150_000_000) }
        let watch = await Watch.start(ctx)
        if let item, press(item) {
            // Give a slow reaction (a page loading, a sheet opening) time to show before clicking again,
            // so a button that did work is never pressed twice.
            for wait in [300_000_000, 600_000_000] as [UInt64] {
                try await Task.sleep(nanoseconds: wait)
                if await watch.changed(near: point) { return "clicked \(name)" }
            }
        }
        guard let point else { return "clicked \(name) (nothing on screen changed)" }
        postClick(at: point, count: 1, right: false, ctx: ctx)
        try await Task.sleep(nanoseconds: 300_000_000)
        if await watch.changed(near: point) { return "clicked \(name)" }
        if item == nil {
            // The control the agent saw there on its last look, else whatever the app reports there now.
            // Apps can lag a moment behind a change (a button fading in after a scroll), so ask twice.
            let pressable: Set<String> = ["Button", "Link", "CheckBox", "RadioButton", "MenuItem", "MenuButton",
                                          "PopUpButton", "Cell", "Row", "OutlineRow", "Tab", "DisclosureTriangle", "Incrementor"]
            let seen = ctx.items.filter { $0.frame.contains(point) && pressable.contains($0.role) }
                .min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
            var tries: [() -> (AXUIElement, String)?] = []
            if let seen { tries.append { (seen.element, seen.role) } }
            tries.append { element(at: point, ctx: ctx) }
            tries.append { element(at: point, ctx: ctx).flatMap { pressable.contains($0.1) ? $0 : nil } }
            var pressed: [AXUIElement] = []
            for (i, next) in tries.enumerated() {
                if i == tries.count - 1 { try await Task.sleep(nanoseconds: 400_000_000) }
                guard let (el, role) = next(), !pressed.contains(where: { CFEqual($0, el) }) else { continue }
                pressed.append(el)
                guard press(el, role: role) else { continue }
                for wait in [300_000_000, 500_000_000] as [UInt64] {
                    try await Task.sleep(nanoseconds: wait)
                    if await watch.changed(near: point) { return "clicked \(name)" }
                }
            }
        }
        return "clicked \(name) (nothing on screen changed)"
    }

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

    /// Scrolls whatever is under `p`, the way the user's scroll wheel would, and checks it moved.
    /// Tries wheel clicks sent to that app, then the scroll area's own scroll bar through
    /// accessibility, then smooth trackpad-style scrolling, which some apps only follow.
    static func scroll(dy: Double, dx: Double, at p: CGPoint, ctx: ActionContext) async throws -> String {
        let vertical = dy != 0
        let amount = vertical ? dy : dx
        let dir = vertical ? (dy > 0 ? "down" : "up") : (dx > 0 ? "right" : "left")
        if isContinuity(ctx.pid) {
            withContinuityHID(at: p, needsFocus: true, ctx: ctx) { hid in
                let rows = min(60, Int(abs(dy).rounded()))
                let cols = min(60, Int(abs(dx).rounded()))
                let count = max(1, max(rows, cols))
                for i in 0..<count {
                    let v: Int32 = i < rows ? (dy > 0 ? -6 : 6) : 0
                    let h: Int32 = i < cols ? (dx > 0 ? -6 : 6) : 0
                    guard v != 0 || h != 0,
                          let e = CGEvent(scrollWheelEvent2Source: hid, units: .line, wheelCount: 2, wheel1: v, wheel2: h, wheel3: 0) else { continue }
                    e.location = p
                    e.post(tap: .cghidEventTap)
                    usleep(14_000)
                }
            }
            return "scrolled \(dir)"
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
    static func postDrag(from a: CGPoint, to b: CGPoint, ctx: ActionContext) {
        if isContinuity(ctx.pid) {
            withContinuityHID(at: a, needsFocus: true, ctx: ctx) { hid in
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

