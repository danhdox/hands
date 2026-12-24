import AppKit
import ApplicationServices

/// An on-screen control read from the macOS accessibility tree. `frame` is in global points, top-left origin.
struct AXItem {
    let id: Int
    let role: String
    let title: String
    let frame: CGRect
    let element: AXUIElement
}

/// Reads the focused window's controls so Claude can point at an exact element
/// instead of guessing pixels. Needs Accessibility permission; without it Hands
/// falls back to the screenshot alone. Apps that draw their own UI (pro video apps,
/// Blender, games) expose little here, so the screenshot still matters.
// Private but long-stable accessibility calls, also used by window switchers:
// map an AX window to its window-server id, and reach windows on other desktops.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError
@_silgen_name("_AXUIElementCreateWithRemoteToken")
private func _AXUIElementCreateWithRemoteToken(_ token: CFData) -> Unmanaged<AXUIElement>?

enum AXSnapshot {
    static func cgWindowID(of el: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(el, &id) == .success && id != 0 ? id : nil
    }

    /// The accessibility element for a window-server window, on any desktop.
    static func axWindow(pid: pid_t, windowID: CGWindowID) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        let visible: [AXUIElement] = attribute(app, kAXWindowsAttribute) ?? []
        if let w = visible.first(where: { cgWindowID(of: $0) == windowID }) { return w }
        // Windows on other desktops aren't listed; find them by element id.
        var token = Data(count: 20)
        token.withUnsafeMutableBytes { b in
            b.storeBytes(of: pid, toByteOffset: 0, as: pid_t.self)
            b.storeBytes(of: Int32(0), toByteOffset: 4, as: Int32.self)
            b.storeBytes(of: Int32(0x636f_636f), toByteOffset: 8, as: Int32.self)   // 'coco'
        }
        let deadline = Date().addingTimeInterval(2.5)
        for elementID: UInt64 in 0..<200_000 where elementID % 512 != 0 || Date() < deadline {
            if Date() >= deadline { break }
            token.withUnsafeMutableBytes { $0.storeBytes(of: elementID, toByteOffset: 12, as: UInt64.self) }
            guard let el = _AXUIElementCreateWithRemoteToken(token as CFData)?.takeRetainedValue() else { continue }
            if cgWindowID(of: el) == windowID, (attribute(el, kAXRoleAttribute) as String?) == (kAXWindowRole as String) { return el }
        }
        return nil
    }

    static var trusted: Bool { AXIsProcessTrusted() }

    static func promptForTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    private static let roles: Set<String> = [
        "AXButton", "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton",
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSlider", "AXIncrementor",
        "AXLink", "AXMenuItem", "AXMenuBarItem", "AXTab", "AXCell", "AXRow", "AXOutlineRow",
        "AXDisclosureTriangle", "AXSegment", "AXStaticText", "AXImage", "AXColorWell",
    ]

    /// Reads controls of one app window. `window` picks the AX window whose frame matches
    /// (so background agents read their own window); otherwise the app's focused window.
    static func collect(pid: pid_t, within bounds: CGRect, window: CGRect? = nil, windowID: CGWindowID? = nil, limit: Int = 160, waitForWeb: Int = 3) -> [AXItem] {
        guard trusted else { return [] }
        let app = AXUIElementCreateApplication(pid)
        // On a Mac that is far behind, an app needs longer to answer; stopping at the usual time loses half the window.
        let lag = ActionRunner.lag
        let deadline = Date().addingTimeInterval(1.5 * lag)
        AXUIElementSetMessagingTimeout(app, Float(0.25 * lag))
        let firstLook = exposeWebContent(app) || waitForWeb < 3
        var sawWeb = false

        var queue: [(AXUIElement, Int)] = []
        var windows: [AXUIElement] = attribute(app, kAXWindowsAttribute) ?? []
        while windows.isEmpty, windowID != nil, lag > 1, Date() < deadline {
            usleep(100_000)
            windows = attribute(app, kAXWindowsAttribute) ?? []
        }
        if let windowID, let w = axWindow(pid: pid, windowID: windowID) {
            queue.append((w, 0))
        } else if let window, let match = windows.first(where: { frame($0).map { close($0, window) } ?? false }) {
            queue.append((match, 0))
        } else if let w: AXUIElement = attribute(app, kAXFocusedWindowAttribute) {
            queue.append((w, 0))
        } else {
            queue.append(contentsOf: windows.prefix(2).map { ($0, 0) })
        }

        var items: [AXItem] = []
        var seenFrames = Set<String>()
        var visited = 0
        var incomplete = false
        var asked: [AXUIElement: Int] = [:]
        // No window to read isn't the same as an empty one.
        let foundNothing = queue.isEmpty

        while !queue.isEmpty, visited < 12000, items.count < limit, Date() < deadline {
            let (el, depth) = queue.removeFirst()
            visited += 1
            let node = Node(el)
            if node.unanswered {
                // Ask again after the rest, a few times, before leaving it out.
                asked[el, default: 0] += 1
                if asked[el]! < 4 { queue.append((el, depth)) } else { incomplete = true }
                continue
            }
            var role = node.role
            if role == "AXWebArea" { sawWeb = true }
            // Web text editors (contenteditable) often show up as plain groups; an editable one is a text area.
            if role == "AXGroup", let ancestor: AXUIElement = attribute(el, "AXEditableAncestor"), CFEqual(ancestor, el) {
                role = "AXTextArea"
            }
            if roles.contains(role), let f = node.frame, f.width > 3, f.height > 3, f.intersects(bounds) {
                var label = node.title
                // A named read-out ("Edit field" in Calculator) is only useful with what it reads.
                if role == "AXStaticText", let v = node.value, !v.isEmpty, !label.isEmpty, !v.hasPrefix(label), !label.contains(v) {
                    label += ": " + v.prefix(80)
                }
                let key = "\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width)),\(Int(f.height))"
                if !(role == "AXStaticText" && label.isEmpty), !seenFrames.contains(key) {
                    seenFrames.insert(key)
                    items.append(AXItem(id: items.count, role: String(role.dropFirst(2)), title: label, frame: f, element: el))
                }
            }
            if depth < 64, let kids = node.children {
                queue.append(contentsOf: kids.map { ($0, depth + 1) })
            }
        }
        lastSawWebPage = sawWeb
        lastWasIncomplete = incomplete || (foundNothing && windowID != nil) || (!queue.isEmpty && items.count < limit && visited < 12000)
        // A browser that was just asked for its page takes a moment more to build it
        // (Chrome takes about two seconds), so look again for a few seconds.
        if waitForWeb > 0, firstLook, !sawWeb, isChromium(pid) {
            usleep(1_000_000)
            return collect(pid: pid, within: bounds, window: window, windowID: windowID, limit: limit, waitForWeb: waitForWeb - 1)
        }
        return items
    }

    /// Everything a walk needs from one element, read in a single round trip to the app instead of
    /// seven or more. A window has hundreds of elements, and an app in the background answers each
    /// request slowly, so this is most of what a look costs.
    private struct Node {
        var role = ""
        var unanswered = false      // the app didn't answer in time, so this element and what's under it are missing
        var frame: CGRect?
        var title = ""
        var value: String?
        var children: [AXUIElement]?

        private static let names = [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXTitleAttribute,
                                    kAXDescriptionAttribute, kAXHelpAttribute, kAXValueAttribute, kAXChildrenAttribute] as CFArray

        init(_ el: AXUIElement) {
            var raw: CFArray?
            var result = AXUIElementCopyMultipleAttributeValues(el, Node.names, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
            // A busy app can miss the short time it is given to answer: ask once more, and if it still
            // hasn't answered leave this element out, rather than wait again for each attribute in turn.
            if result == .cannotComplete {
                raw = nil
                result = AXUIElementCopyMultipleAttributeValues(el, Node.names, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
                if result == .cannotComplete { unanswered = true; return }
            }
            guard result == .success, let v = raw as? [Any], v.count == 8 else {
                // An app that can't answer in one go is asked the long way.
                role = AXSnapshot.attribute(el, kAXRoleAttribute) ?? ""
                frame = AXSnapshot.frame(el)
                title = AXSnapshot.title(of: el, role: role)
                value = AXSnapshot.string(el, kAXValueAttribute as String)
                children = AXSnapshot.attribute(el, kAXChildrenAttribute)
                return
            }
            role = v[0] as? String ?? ""
            if CFGetTypeID(v[1] as CFTypeRef) == AXValueGetTypeID(), CFGetTypeID(v[2] as CFTypeRef) == AXValueGetTypeID() {
                var p = CGPoint.zero, s = CGSize.zero
                if AXValueGetValue(v[1] as! AXValue, .cgPoint, &p), AXValueGetValue(v[2] as! AXValue, .cgSize, &s) {
                    frame = CGRect(origin: p, size: s)
                }
            }
            value = v[6] as? String
            for i in 3...6 {
                guard let s = v[i] as? String else { continue }
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
                if !t.isEmpty { title = String(t.prefix(60)); break }
            }
            children = v[7] as? [AXUIElement]
        }
    }

    /// Chrome and Electron apps only build their page's accessibility tree when asked;
    /// this asks, once per app, so web buttons and text boxes can be pressed and typed into.
    private static var exposed = Set<pid_t>()
    /// Whether the last `collect` found a web page in the window.
    static var lastSawWebPage = false
    /// Whether the last `collect` had to leave elements out because the app didn't answer in time.
    static var lastWasIncomplete = false
    @discardableResult
    static func exposeWebContent(_ app: AXUIElement) -> Bool {
        var pid: pid_t = 0
        AXUIElementGetPid(app, &pid)
        guard !exposed.contains(pid) else { return false }
        exposed.insert(pid)
        let manual = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
        // Current Chrome builds (and browsers built on it: Edge, Brave, Arc, Vivaldi, Opera) only build
        // the page's tree once an assistive app asks for the enhanced interface. Only ask Chromium
        // apps: in other apps that setting can make window moves stutter.
        let chromium = isChromium(pid)
        if chromium { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
        if manual || chromium { usleep(600_000) }   // give the app a moment to build the tree
        return true
    }

    /// Chromium-based apps ship a "<Name> Framework.framework" (Chrome, Edge, Brave, Arc, Electron apps).
    static func isChromium(_ pid: pid_t) -> Bool {
        guard let url = NSRunningApplication(processIdentifier: pid)?.bundleURL?.appendingPathComponent("Contents/Frameworks"),
              let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return false }
        return names.contains { $0.hasSuffix(" Framework.framework") }
    }

    private static func close(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 6 && abs(a.minY - b.minY) < 6 && abs(a.width - b.width) < 6 && abs(a.height - b.height) < 6
    }

    static func windowFrames(pid: pid_t) -> [CGRect] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        let windows: [AXUIElement] = attribute(app, kAXWindowsAttribute) ?? []
        return windows.compactMap { frame($0) }
    }

    /// The element with keyboard focus inside an app, even when the app is in the background.
    static func focusedElement(pid: pid_t) -> AXUIElement? {
        attribute(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute)
    }

    static func focusedWindow(pid: pid_t) -> AXUIElement? {
        attribute(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute)
    }

    /// The app's focused window frame, if it reports one.
    static func focusedWindowFrame(pid: pid_t) -> CGRect? {
        let app = AXUIElementCreateApplication(pid)
        guard let w: AXUIElement = attribute(app, kAXFocusedWindowAttribute) else { return nil }
        return frame(w)
    }

    static func windowFrame(of el: AXUIElement) -> CGRect? {
        guard let w: AXUIElement = attribute(el, kAXWindowAttribute) else { return nil }
        return frame(w)
    }

    /// Window-server id of the window an element is in.
    static func windowIDOf(element el: AXUIElement) -> CGWindowID? {
        guard let w: AXUIElement = attribute(el, kAXWindowAttribute) else { return nil }
        return cgWindowID(of: w)
    }

    static func windowFrameOf(_ el: AXUIElement) -> CGRect? { frame(el) }

    static func sameFrame(_ a: CGRect, _ b: CGRect) -> Bool { close(a, b) }

    static func number(_ el: AXUIElement, _ name: String) -> Double? { (attribute(el, name) as NSNumber?)?.doubleValue }

    static func string(_ el: AXUIElement, _ name: String) -> String? { attribute(el, name) }
    static func attributeBool(_ el: AXUIElement, _ name: String) -> Bool? { (attribute(el, name) as NSNumber?)?.boolValue }
    static func elements(_ el: AXUIElement, _ name: String) -> [AXUIElement] { attribute(el, name) ?? [] }
    static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? { attribute(el, name) }

    private static func title(of el: AXUIElement, role: String) -> String {
        let keys = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXValueAttribute]
        for k in keys {
            if let s: String = attribute(el, k) {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
                if !t.isEmpty { return String(t.prefix(60)) }
            }
        }
        return ""
    }

    private static func attribute<T>(_ el: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success, let value else { return nil }
        return value as? T
    }

    private static func frame(_ el: AXUIElement) -> CGRect? {
        var pv: CFTypeRef?
        var sv: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pv) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sv) == .success,
              let pv, let sv,
              CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID()
        else { return nil }
        var p = CGPoint.zero
        var s = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &p)
        AXValueGetValue(sv as! AXValue, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }
}
