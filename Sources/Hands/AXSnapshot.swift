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
enum AXSnapshot {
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
    static func collect(pid: pid_t, within bounds: CGRect, window: CGRect? = nil, limit: Int = 160) -> [AXItem] {
        guard trusted else { return [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)

        var queue: [(AXUIElement, Int)] = []
        let windows: [AXUIElement] = attribute(app, kAXWindowsAttribute) ?? []
        if let window, let match = windows.first(where: { frame($0).map { close($0, window) } ?? false }) {
            queue.append((match, 0))
        } else if let w: AXUIElement = attribute(app, kAXFocusedWindowAttribute) {
            queue.append((w, 0))
        } else {
            queue.append(contentsOf: windows.prefix(2).map { ($0, 0) })
        }

        var items: [AXItem] = []
        var seenFrames = Set<String>()
        var visited = 0
        let deadline = Date().addingTimeInterval(0.6)

        while !queue.isEmpty, visited < 4000, items.count < limit, Date() < deadline {
            let (el, depth) = queue.removeFirst()
            visited += 1
            let role: String = attribute(el, kAXRoleAttribute) ?? ""
            if roles.contains(role), let f = frame(el), f.width > 3, f.height > 3, f.intersects(bounds) {
                let label = title(of: el, role: role)
                let key = "\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width)),\(Int(f.height))"
                if !(role == "AXStaticText" && label.isEmpty), !seenFrames.contains(key) {
                    seenFrames.insert(key)
                    items.append(AXItem(id: items.count, role: String(role.dropFirst(2)), title: label, frame: f, element: el))
                }
            }
            if depth < 30, let kids: [AXUIElement] = attribute(el, kAXChildrenAttribute) {
                queue.append(contentsOf: kids.map { ($0, depth + 1) })
            }
        }
        return items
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

    static func string(_ el: AXUIElement, _ name: String) -> String? { attribute(el, name) }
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
