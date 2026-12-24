import Foundation

/// Agents name keys the way other tools taught them: "page_down", "PageDown", "ArrowLeft", "Return",
/// "ctrl+c", "⌘S". This turns any of those into the one spelling the rest of Hands knows
/// ("pagedown", "left", "cmd+s"), so a key press isn't refused over its spelling.
enum KeyNames {
    private static let modifiers: [String: String] = [
        "cmd": "cmd", "command": "cmd", "meta": "cmd", "super": "cmd", "win": "cmd", "⌘": "cmd",
        "shift": "shift", "⇧": "shift",
        "opt": "opt", "option": "opt", "alt": "opt", "⌥": "opt",
        "ctrl": "ctrl", "control": "ctrl", "⌃": "ctrl",
    ]

    private static let keys: [String: String] = [
        "return": "return", "enter": "return", "ret": "return", "↩": "return", "kpenter": "return", "numpadenter": "return",
        "tab": "tab", "⇥": "tab",
        "space": "space", "spacebar": "space", "spc": "space",
        "delete": "delete", "backspace": "delete", "bksp": "delete", "⌫": "delete",
        "forwarddelete": "forwarddelete", "deleteforward": "forwarddelete", "fwddelete": "forwarddelete", "del": "forwarddelete", "⌦": "forwarddelete",
        "escape": "escape", "esc": "escape", "⎋": "escape",
        "left": "left", "arrowleft": "left", "leftarrow": "left", "←": "left",
        "right": "right", "arrowright": "right", "rightarrow": "right", "→": "right",
        "up": "up", "arrowup": "up", "uparrow": "up", "↑": "up",
        "down": "down", "arrowdown": "down", "downarrow": "down", "↓": "down",
        "home": "home", "end": "end",
        "pageup": "pageup", "pgup": "pageup", "prior": "pageup", "⇞": "pageup",
        "pagedown": "pagedown", "pgdn": "pagedown", "pgdown": "pagedown", "next": "pagedown", "⇟": "pagedown",
        "minus": "-", "hyphen": "-", "dash": "-", "equal": "=", "equals": "=", "comma": ",", "period": ".", "dot": ".",
        "slash": "/", "backslash": "\\", "semicolon": ";", "quote": "'", "apostrophe": "'", "backtick": "`", "grave": "`",
        "leftbracket": "[", "bracketleft": "[", "rightbracket": "]", "bracketright": "]",
    ]

    /// "Cmd + Shift + Page_Down" → "cmd+shift+pagedown". A name it doesn't know is passed on lower-cased.
    static func canonical(_ combo: String) -> String {
        var text = combo.trimmingCharacters(in: .whitespaces)
        // Symbols written without a plus: "⌘⇧S".
        for symbol in ["⌘", "⇧", "⌥", "⌃"] { text = text.replacingOccurrences(of: symbol, with: symbol + "+") }
        // A plus sign as the key itself ("cmd++") is the "=" key with shift.
        var plusKey = false
        if text.hasSuffix("++") || text == "+" { text = String(text.dropLast()); plusKey = true }
        // "shift-tab", "cmd-shift-z": hyphens between names, when everything before the last is a modifier.
        if !text.contains("+"), text.count > 2 {
            let parts = text.lowercased().split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            if parts.count > 1, parts.dropLast().allSatisfy({ modifiers[$0] != nil }), parts.last != "" {
                text = parts.joined(separator: "+")
            }
        }
        var mods: [String] = [], key: String?
        for raw in text.split(separator: "+", omittingEmptySubsequences: true) {
            var part = raw.trimmingCharacters(in: .whitespaces).lowercased()
            // "page_down", "page-down" and "page down" are one name; a lone "-" or "_" is the key.
            if part.count > 1 { part = part.filter { !"_- ".contains($0) } }
            if part.hasPrefix("key"), part.count > 3 { part = String(part.dropFirst(3)) }   // "KeyA", "key_a"
            if let m = modifiers[part] { if !mods.contains(m) { mods.append(m) } }
            else { key = keys[part] ?? part }
        }
        if plusKey { key = "="; if !mods.contains("shift") { mods.append("shift") } }
        return (mods + [key].compactMap { $0 }).joined(separator: "+")
    }
}
