import AppKit

/// Selecting and styling text while the app stays in the background.
///
/// Selection goes through accessibility (AXSelectedTextRange), which works in any app. Styling can't
/// go through the app's menus or format bar: a background app has no key window, so Bold is greyed
/// out and its command goes nowhere. TextEdit takes it through its scripting instead (Apple Events),
/// which needs the user's one-time "Hands wants to control TextEdit" approval.
enum TextFormat {
    /// `select`: selects `words` (case-insensitive, first match) in the text element, or all of it when empty.
    static func select(_ words: String, in element: AXUIElement) throws -> String {
        let full = (value(element, kAXValueAttribute) as? String) ?? ""
        let ns = full as NSString
        var range = NSRange(location: 0, length: ns.length)
        if !words.isEmpty {
            range = ns.range(of: words, options: .caseInsensitive)
            guard range.location != NSNotFound else { throw HandsError.message("I couldn't find \"\(words.prefix(60))\" in that text.") }
        }
        var r = CFRange(location: range.location, length: range.length)
        guard let v = AXValueCreate(.cfRange, &r),
              AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, v) == .success else {
            throw HandsError.message("That text field doesn't let me select text.")
        }
        return words.isEmpty ? "selected all the text" : "selected \"\(ns.substring(with: range).prefix(60))\""
    }

    /// `format`: makes the selection (or all the text, with nothing selected) bold, italic or plain.
    @MainActor static func format(_ style: String, in element: AXUIElement, pid: pid_t, windowTitle: String) throws -> String {
        let style = style.lowercased().trimmingCharacters(in: .whitespaces)
        guard ["bold", "italic", "plain", "regular"].contains(style) else {
            throw HandsError.message("format takes bold, italic or plain.")
        }
        guard NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.TextEdit" else {
            throw HandsError.message("format works in TextEdit. In other apps, use their own bold or style button, or a menu.")
        }
        var range = CFRange(location: 0, length: 0)
        if let v = value(element, kAXSelectedTextRangeAttribute) { AXValueGetValue(v as! AXValue, .cfRange, &range) }
        if range.length == 0 { range = CFRange(location: 0, length: (value(element, kAXNumberOfCharactersAttribute) as? Int) ?? 0) }
        guard range.length > 0 else { throw HandsError.message("There's no text to format.") }

        // One command per run of the same font, each turned into its bold/italic/plain face.
        let fm = NSFontManager.shared
        var commands: [String] = []
        for run in fontRuns(element, range) {
            guard let font = NSFont(name: run.name, size: run.size) else { continue }
            let target: NSFont
            switch style {
            case "bold": target = fm.convert(font, toHaveTrait: .boldFontMask)
            case "italic": target = fm.convert(font, toHaveTrait: .italicFontMask)
            default: target = fm.convert(fm.convert(font, toNotHaveTrait: .boldFontMask), toNotHaveTrait: .italicFontMask)
            }
            let first = run.location + 1, last = run.location + run.length
            commands.append("set font of characters \(first) thru \(last) of text of d to \"\(escape(target.fontName))\"")
        }
        guard !commands.isEmpty else { throw HandsError.message("I couldn't read that text's font.") }
        let source = """
        tell application id "com.apple.TextEdit"
            set d to front document
            try
                set d to first document whose name is "\(escape(windowTitle))"
            end try
            \(commands.joined(separator: "\n    "))
        end tell
        """
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error {
            let code = error[NSAppleScript.errorNumber] as? Int ?? 0
            if code == -1743 || code == -1744 {
                throw HandsError.message("macOS hasn't let Hands control TextEdit yet. Ask the user to allow Hands for TextEdit in System Settings > Privacy & Security > Automation.")
            }
            throw HandsError.message("TextEdit didn't take the change (\(error[NSAppleScript.errorMessage] as? String ?? "error \(code)")).")
        }
        let now = fontRuns(element, CFRange(location: range.location, length: min(range.length, 200))).first?.name ?? "?"
        return "made \(range.length) characters \(style == "regular" ? "plain" : style) (now \(now))"
    }

    private struct Run { let location: Int, length: Int, name: String, size: CGFloat }

    private static func fontRuns(_ element: AXUIElement, _ range: CFRange) -> [Run] {
        var r = range
        guard let v = AXValueCreate(.cfRange, &r) else { return [] }
        var out: CFTypeRef?
        AXUIElementCopyParameterizedAttributeValue(element, kAXAttributedStringForRangeParameterizedAttribute as CFString, v, &out)
        guard let s = out as? NSAttributedString else { return [] }
        var runs: [Run] = []
        s.enumerateAttribute(NSAttributedString.Key("AXFont"), in: NSRange(location: 0, length: s.length)) { value, sub, _ in
            guard let f = value as? [String: Any], let name = f["AXFontName"] as? String else { return }
            let size = (f["AXFontSize"] as? NSNumber).map { CGFloat($0.doubleValue) } ?? 12
            runs.append(Run(location: range.location + sub.location, length: sub.length, name: name, size: size))
        }
        return runs
    }

    private static func value(_ e: AXUIElement, _ attr: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success ? v : nil
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// The element an action names, or the app's focused text element.
    static func textElement(_ action: Action, ctx: ActionContext) -> AXUIElement? {
        if let id = action.element, let item = ctx.items.first(where: { $0.id == id }) { return item.element }
        let app = AXUIElementCreateApplication(ctx.pid)
        return value(app, kAXFocusedUIElementAttribute).map { $0 as! AXUIElement }
    }
}
