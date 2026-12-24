import AppKit
import ApplicationServices

/// macOS Open and Save panels. Another process draws them, so clicks and keys sent to the app never arrive.
/// Their controls do answer to accessibility though, so files, folders, buttons and text fields all work in
/// the background. Only what that can't do (Go to Folder, for one) needs the real mouse and keyboard.
@MainActor
enum FilePanel {
    /// The panel in the agent's window (the window itself, or a sheet on it), by the name macOS gives it.
    static func find(_ ctx: ActionContext) -> AXUIElement? {
        guard let id = ctx.windowID, let w = AXSnapshot.axWindow(pid: ctx.pid, windowID: id) else { return nil }
        let sheets = AXSnapshot.elements(w, kAXChildrenAttribute as String).filter { AXSnapshot.string($0, kAXRoleAttribute as String) == "AXSheet" }
        return ([w] + sheets).first { ["open-panel", "save-panel"].contains(AXSnapshot.string($0, "AXIdentifier") ?? "") }
    }

    /// Does one step in the background. Returns nil if only the real mouse or keyboard can do it.
    static func perform(_ a: Action, item: AXItem?, at point: CGPoint?, name: String, ctx: ActionContext) async throws -> String? {
        guard let panel = find(ctx) else { return nil }
        switch a.type {
        case "click", "double_click":
            // The smallest thing the agent saw there, when it gave a spot and not a control.
            guard let target = item ?? point.flatMap({ p in
                ctx.items.filter { $0.frame.contains(p) }.min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
            }) else { return nil }
            if a.confirmed != true, let blocked = await ActionRunner.dangerousClickLabel(item: target, at: point, ctx: ctx) {
                throw HandsError.message("BLOCKED: refused to click \"\(blocked)\" without explicit confirmation.")
            }
            if select(target.element) {
                guard a.type == "double_click" else { return "selected \(name)" }
                try await Task.sleep(nanoseconds: 300_000_000)
                return try await press(button("OKButton", in: panel)) ? "opened \(name)" : nil
            }
            if ["TextField", "SearchField", "TextArea", "ComboBox"].contains(target.role) {
                return set(target.element, kAXFocusedAttribute, kCFBooleanTrue) ? "put the cursor in \(name)" : nil
            }
            return try await press(target.element) ? "pressed \(name)" : nil
        case "type":
            let field = item?.element ?? point.flatMap { p in ctx.items.first { $0.role.contains("Text") && $0.role != "StaticText" && $0.frame.contains(p) }?.element }
                ?? AXSnapshot.focusedElement(pid: ctx.pid)
            guard let field, ["AXTextField", "AXSearchField", "AXComboBox"].contains(AXSnapshot.string(field, kAXRoleAttribute as String) ?? ""),
                  !ActionRunner.isSecure(field) else { return nil }
            // The name field starts with its whole name selected, so typing replaces it there as well.
            guard let text = a.text, set(field, kAXValueAttribute, text as CFString) else { return nil }
            try await Task.sleep(nanoseconds: 150_000_000)
            return AXSnapshot.string(field, kAXValueAttribute as String) == text ? "typed \"\(text.prefix(60))\"" : nil
        case "key":
            switch (a.keys ?? "").lowercased() {
            case "return", "enter": return try await press(button("OKButton", in: panel)) ? "pressed the panel's main button" : nil
            case "escape", "esc":
                return try await press(button("CancelButton", in: panel)) ? "closed the panel" : nil
            default: return nil
            }
        default: return nil
        }
    }

    /// Presses a button, first giving it a moment to stop being greyed out (Open is, until the selection arrives).
    private static func press(_ button: AXUIElement?) async throws -> Bool {
        guard let button else { return false }
        for _ in 0..<20 where AXSnapshot.attributeBool(button, kAXEnabledAttribute as String) == false { try await Task.sleep(nanoseconds: 100_000_000) }
        if AXSnapshot.attributeBool(button, kAXEnabledAttribute as String) == false {
            throw HandsError.message("That button is greyed out. Select a file or folder first, then look again.")
        }
        // A press that closes the panel often reports "cannot complete": the panel is gone before it can answer.
        return [.success, .cannotComplete].contains(AXUIElementPerformAction(button, kAXPressAction as CFString))
    }

    /// The panel's Open/Save or Cancel button, by the name macOS gives it in every language.
    private static func button(_ id: String, in panel: AXUIElement) -> AXUIElement? {
        var queue = [panel], seen = 0
        while !queue.isEmpty, seen < 400 {
            let el = queue.removeFirst(); seen += 1
            let role = AXSnapshot.string(el, kAXRoleAttribute as String) ?? ""
            if role == "AXButton", AXSnapshot.string(el, "AXIdentifier") == id { return el }
            // The file list can be huge and never holds the button.
            if !["AXOutline", "AXList", "AXTable", "AXBrowser"].contains(role) { queue += AXSnapshot.elements(el, kAXChildrenAttribute as String) }
        }
        return nil
    }

    private static func set(_ el: AXUIElement, _ attribute: String, _ value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(el, attribute as CFString, value) == .success
    }

    /// Selects a file or sidebar row, and checks it took. A row takes "selected" itself. An icon sits in a
    /// group, in a section, in the list that holds the selection, and that list wants the group.
    private static func select(_ el: AXUIElement) -> Bool {
        var at = el, entry: AXUIElement?
        for _ in 0..<8 {
            let role = AXSnapshot.string(at, kAXRoleAttribute as String) ?? ""
            if ["AXButton", "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXTextField", "AXDisclosureTriangle", "AXWindow", "AXSheet"].contains(role) { return false }
            if role == "AXRow" {
                return set(at, kAXSelectedAttribute, kCFBooleanTrue) && settles { AXSnapshot.attributeBool(at, kAXSelectedAttribute as String) == true }
            }
            guard let parent = AXSnapshot.element(at, kAXParentAttribute as String) else { return false }
            if AXSnapshot.string(parent, kAXRoleAttribute as String) == "AXList" {
                let entry = entry ?? at
                var settable: DarwinBoolean = false
                if AXUIElementIsAttributeSettable(parent, kAXSelectedChildrenAttribute as CFString, &settable) == .success, settable.boolValue {
                    return set(parent, kAXSelectedChildrenAttribute, [entry] as CFArray)
                        && settles { AXSnapshot.elements(parent, kAXSelectedChildrenAttribute as String).contains { CFEqual($0, entry) } }
                }
            }
            if entry == nil, AXSnapshot.string(parent, kAXRoleAttribute as String) == "AXList" { entry = at }
            at = parent
        }
        return false
    }

    private static func settles(_ done: () -> Bool) -> Bool {
        for _ in 0..<15 { if done() { return true }; usleep(60_000) }
        return false
    }
}
