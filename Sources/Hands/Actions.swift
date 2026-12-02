import AppKit
import ApplicationServices

/// One step Claude asked Hands to perform. Coordinates are screenshot pixels.
struct Action: Codable {
    var type: String          // click | double_click | right_click | type | set_value | key | menu | scroll | open_app | use_window | wait
    var element: Int?         // accessibility element id, preferred over x/y
    var x: Double?
    var y: Double?
    var text: String?         // type / set_value text, menu path ("File > New"), app name
    var keys: String?         // for key, e.g. "cmd+s", "return"
    var dy: Double?           // for scroll, lines; positive scrolls down
    var window: Int?          // for use_window
    var x2: Double?           // drag destination, screenshot pixels
    var y2: Double?
    var to: Int?              // drag destination element id (preferred over x2/y2)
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
            if let item, press(item) { return "clicked \(name)" }
            guard let point else { throw HandsError.message("I didn't know where to click.") }
            postClick(at: point, count: 1, right: false, ctx: ctx)
            return "clicked \(name)"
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
               ScreenGrabber.change(before, after, around: from) < 0.004, ScreenGrabber.change(before, after, around: to) < 0.004 {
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
            // With an element, the key goes to that field; otherwise to whatever has focus in the agent's window.
            try withKeyboard(ctx, focusing: item?.element) { try pressKeys(action.keys ?? "", pid: ctx.pid) }
            return "pressed \(action.keys ?? "")"
        case "menu":
            try chooseMenu(action.text ?? "", pid: ctx.pid)
            return "chose \(action.text ?? "") from the menu"
        case "scroll":
            scroll(lines: action.dy ?? 3, at: point ?? CGPoint(x: ctx.shot.bounds.midX, y: ctx.shot.bounds.midY), ctx: ctx)
            return "scrolled"
        case "wait":
            try await Task.sleep(nanoseconds: 800_000_000)
            return "waited"
        default:
            throw HandsError.message("I don't know how to \(action.type).")
        }
    }

    // MARK: Accessibility

    /// Presses an element without the mouse: press, else pick/select it, else confirm it.
    static func press(_ item: AXItem) -> Bool {
        let el = item.element
        if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success { return true }
        if ["Row", "OutlineRow", "Cell", "Tab"].contains(item.role),
           AXUIElementSetAttributeValue(el, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success { return true }
        if AXUIElementPerformAction(el, kAXPickAction as CFString) == .success { return true }
        return AXUIElementPerformAction(el, kAXConfirmAction as CFString) == .success
    }

    /// Chooses a menu command by path, e.g. "File > New Document", through accessibility.
    static func chooseMenu(_ path: String, pid: pid_t) throws {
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
            let titles = kids.map { (AXSnapshot.string($0, kAXTitleAttribute as String) ?? "").lowercased().replacingOccurrences(of: "…", with: "...") }
            let want = part.replacingOccurrences(of: "…", with: "...")
            guard let idx = titles.firstIndex(of: want) ?? titles.firstIndex(where: { $0.hasPrefix(want) }) else {
                throw HandsError.message("I couldn't find \(parts[i]) in the menu.")
            }
            current = kids[idx]
            if i == parts.count - 1 {
                guard AXUIElementPerformAction(current, kAXPressAction as CFString) == .success else {
                    throw HandsError.message("That menu item didn't respond.")
                }
            }
        }
    }

    /// True when `frame` is the agent's window (or the agent has no specific window).
    static func inTargetWindow(_ frame: CGRect?, _ ctx: ActionContext) -> Bool {
        guard let id = ctx.windowID else { return true }
        guard let frame, let w = Windows.find(id) else { return false }
        return AXSnapshot.sameFrame(frame, w.frame)
    }

    static func isSecure(_ el: AXUIElement) -> Bool {
        AXSnapshot.string(el, kAXSubroleAttribute as String) == (kAXSecureTextFieldSubrole as String)
    }

    // MARK: Typing

    /// Types into a field without taking keyboard focus from the user: inserts through
    /// accessibility when the field allows it, else sends keystrokes to that app only.
    static func typeText(_ text: String, into element: AXUIElement?, at point: CGPoint?, ctx: ActionContext) throws {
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
        for keyDown in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: keyDown)
            e?.flags = flags
            e?.postToPid(pid)
            usleep(30_000)
        }
    }

    // MARK: Mouse, sent to the app only

    /// Clicks inside the target window by sending the events to that app alone.
    /// The real pointer stays where the user left it.
    static func postClick(at point: CGPoint, count: Int, right: Bool, ctx: ActionContext) {
        let down: CGEventType = right ? .rightMouseDown : .leftMouseDown
        let up: CGEventType = right ? .rightMouseUp : .leftMouseUp
        let button: CGMouseButton = right ? .right : .left
        for clickNumber in 1...max(1, count) {
            for type in [down, up] {
                guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { continue }
                e.setIntegerValueField(.mouseEventClickState, value: Int64(clickNumber))
                if let w = ctx.windowID {
                    e.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(w))
                    e.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(w))
                }
                e.postToPid(ctx.pid)
                usleep(type == down ? 30_000 : 60_000)
            }
        }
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
        func post(_ type: CGEventType, _ p: CGPoint) {
            guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: .left) else { return }
            e.setIntegerValueField(.mouseEventClickState, value: 1)
            if let w = ctx.windowID {
                e.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(w))
                e.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(w))
            }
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

    static func scroll(lines: Double, at point: CGPoint, ctx: ActionContext) {
        guard let e = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1,
                              wheel1: Int32(-lines.rounded()), wheel2: 0, wheel3: 0) else { return }
        e.location = point
        if let w = ctx.windowID {
            e.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(w))
            e.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(w))
        }
        e.postToPid(ctx.pid)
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
                    "\(NSHomeDirectory())/Applications", "/Applications/Utilities"]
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
