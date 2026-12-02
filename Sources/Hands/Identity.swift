import AppKit

/// Who is driving a cursor: Claude, Codex, Antigravity, Grok, Muse, or any other agent.
/// The icon is the agent's own app icon from this Mac (nothing is bundled with Hands);
/// agents without an app get a drawn glyph. The colour themes its pointer and glass card.
struct AgentIdentity {
    let key: String
    let name: String
    let color: NSColor
    let icon: NSImage
    /// The agent's mark on its own: lifted out of its app icon (no tile behind it) and drawn in its colour.
    @MainActor var mark: NSImage { AgentIdentity.markCache[key] ?? icon }
    @MainActor fileprivate static var markCache: [String: NSImage] = [:]

    private struct Known {
        let key: String, name: String, hex: UInt32?, match: [String], apps: [String], symbol: String
    }

    // Colours are each product's familiar accent. `hex == nil` takes the colour from the app's icon.
    private static let known: [Known] = [
        Known(key: "claude", name: "Claude", hex: 0xD97757, match: ["claude"], apps: ["Claude"], symbol: "sparkle"),
        Known(key: "codex", name: "Codex", hex: 0x10A37F, match: ["codex"], apps: ["Codex"], symbol: "chevron.left.forwardslash.chevron.right"),
        Known(key: "antigravity", name: "Antigravity", hex: 0x4285F4, match: ["antigravity", "agy"], apps: ["Antigravity", "Antigravity IDE"], symbol: "arrow.up.circle"),
        Known(key: "gemini", name: "Gemini", hex: 0x6C8CF5, match: ["gemini"], apps: ["Gemini"], symbol: "sparkles"),
        Known(key: "grok", name: "Grok", hex: 0x8E8E93, match: ["grok"], apps: ["Grok"], symbol: "circle.slash"),
        Known(key: "muse", name: "Muse", hex: nil, match: ["muse"], apps: ["Muse"], symbol: "wand.and.stars"),
        Known(key: "cursor", name: "Cursor", hex: 0x7A7AFF, match: ["cursor"], apps: ["Cursor"], symbol: "cursorarrow"),
        Known(key: "chatgpt", name: "ChatGPT", hex: 0x10A37F, match: ["chatgpt", "openai"], apps: ["ChatGPT"], symbol: "bubble.left"),
    ]

    private static var cache: [String: AgentIdentity] = [:]

    /// From an MCP client's name ("claude-code", "codex-mcp-client"…) and the app it runs inside, if any.
    @MainActor static func resolve(client: String?, hostApp: String?) -> AgentIdentity {
        let cacheKey = "\(client ?? "")|\(hostApp ?? "")"
        if let hit = cache[cacheKey] { return hit }
        // The client's own name wins; the app it runs in is only a fallback (Codex can run inside Claude's app).
        let clientKey = client?.lowercased() ?? ""
        let hostKey = hostApp.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent.lowercased() } ?? ""
        let match = { (text: String) in known.first { k in !text.isEmpty && k.match.contains { text.contains($0) } } }
        let id: AgentIdentity
        if let k = match(clientKey) {
            id = make(k, hostApp: hostKey.contains(k.key) ? hostApp : nil)
        } else if let k = match(hostKey) {
            id = make(k, hostApp: hostApp)
        } else if let hostApp, FileManager.default.fileExists(atPath: hostApp) {
            // Any other agent: its app's own name, icon and colour.
            let icon = NSWorkspace.shared.icon(forFile: hostApp)
            let name = FileManager.default.displayName(atPath: hostApp).replacingOccurrences(of: ".app", with: "")
            id = AgentIdentity(key: name.lowercased(), name: name, color: dominantColor(of: icon) ?? .systemGray, icon: icon)
        } else {
            let name = client.map(prettyName) ?? "Agent"
            id = AgentIdentity(key: name.lowercased(), name: name, color: .systemIndigo, icon: glyph("cursorarrow.rays", color: .systemIndigo))
        }
        if markCache[id.key] == nil { markCache[id.key] = extractMark(from: id.icon, color: id.color) ?? id.icon }
        cache[cacheKey] = id
        return id
    }

    /// Lifts the symbol out of an app icon: estimates the tile's background colour, keeps what differs
    /// from it, and paints that shape in `color`. Returns nil when the icon has no clear mark.
    static func extractMark(from icon: NSImage, color: NSColor) -> NSImage? {
        let side = 96
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        icon.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        func px(_ x: Int, _ y: Int) -> (r: Double, g: Double, b: Double, a: Double) {
            guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return (0, 0, 0, 0) }
            return (c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent)
        }
        // The tile's colour: the median of points just inside its edges.
        let inset = side * 17 / 100, mid = side / 2
        var samples = [(inset, mid), (side - inset, mid), (mid, inset), (mid, side - inset),
                       (inset + 4, inset + 4), (side - inset - 4, inset + 4), (inset + 4, side - inset - 4), (side - inset - 4, side - inset - 4)]
            .map { px($0.0, $0.1) }.filter { $0.a > 0.8 }
        guard samples.count >= 4 else { return nil }
        samples.sort { ($0.r + $0.g + $0.b) < ($1.r + $1.g + $1.b) }
        let bg = samples[samples.count / 2]
        // Only a flat tile gives a clean mark; two-tone or busy tiles fall back to a drawn symbol.
        let spread = samples.map { sqrt(pow($0.r - bg.r, 2) + pow($0.g - bg.g, 2) + pow($0.b - bg.b, 2)) }.sorted()
        guard spread[spread.count * 3 / 4] < 0.25 else { return nil }
        guard let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let c = color.usingColorSpace(.deviceRGB) else { return nil }
        var covered = 0, minX = side, minY = side, maxX = 0, maxY = 0
        for y in 0..<side { for x in 0..<side {
            let p = px(x, y)
            // The tile's own rim (edge shading, outline) isn't part of the mark.
            let lo = side * 15 / 100, hi = side - lo
            guard x > lo, x < hi, y > lo, y < hi else { out.setColor(NSColor(deviceRed: 0, green: 0, blue: 0, alpha: 0), atX: x, y: y); continue }
            let d = sqrt(pow(p.r - bg.r, 2) + pow(p.g - bg.g, 2) + pow(p.b - bg.b, 2))
            let k = max(0, min(1, (d - 0.12) / 0.22)) * p.a
            out.setColor(NSColor(deviceRed: c.redComponent, green: c.greenComponent, blue: c.blueComponent, alpha: k), atX: x, y: y)
            if k > 0.5 { covered += 1; minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y) }
        } }
        // A real mark covers part of the tile, not none of it and not most of it.
        let share = Double(covered) / Double(side * side)
        guard share > 0.02, share < 0.45, maxX > minX, maxY > minY else { return nil }
        let full = NSImage(size: NSSize(width: side, height: side))
        full.addRepresentation(out)
        // Crop to the mark with a little room, square.
        let w = maxX - minX + 1, h = maxY - minY + 1, edge = max(w, h) + 4
        let cx = (minX + maxX) / 2, cy = (minY + maxY) / 2
        let crop = NSRect(x: cx - edge / 2, y: cy - edge / 2, width: edge, height: edge)
        let img = NSImage(size: NSSize(width: edge, height: edge))
        img.lockFocus()
        full.draw(in: NSRect(x: 0, y: 0, width: edge, height: edge), from: crop, operation: .copy, fraction: 1)
        img.unlockFocus()
        return img
    }

    /// Hands' own voice and typed agents: badged with whichever assistant powers them.
    @MainActor static func forBackend(_ backend: AssistantBackend) -> AgentIdentity {
        let client: String
        switch backend {
        case .claude: client = "claude"
        case .agy: client = "antigravity"
        case .codex: client = "codex"
        case .gemini: client = "gemini"
        case .customAPI: client = "agent"
        }
        return resolve(client: client, hostApp: nil)
    }

    private static func make(_ k: Known, hostApp: String?) -> AgentIdentity {
        let appIcon = appPath(named: k.apps, hostApp: hostApp).map { NSWorkspace.shared.icon(forFile: $0) }
        let color = k.hex.map(rgb) ?? appIcon.flatMap(dominantColor) ?? .systemGray
        return AgentIdentity(key: k.key, name: k.name, color: readable(color), icon: appIcon ?? glyph(k.symbol, color: color))
    }

    /// The agent's app on this Mac: the host app if it matches, else one in the Applications folders.
    private static func appPath(named names: [String], hostApp: String?) -> String? {
        if let hostApp, names.contains(where: { hostApp.localizedCaseInsensitiveContains($0) }) { return hostApp }
        let dirs = ["/Applications", "\(NSHomeDirectory())/Applications", "/System/Applications"]
        for dir in dirs { for n in names {
            let p = "\(dir)/\(n).app"
            if FileManager.default.fileExists(atPath: p) { return p }
        } }
        return nil
    }

    private static func prettyName(_ client: String) -> String {
        let base = client.replacingOccurrences(of: "-mcp-client", with: "").replacingOccurrences(of: "-", with: " ")
        return base.split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    /// Keeps agent pointers distinct from the user's own black pointer and visible on white.
    private static func readable(_ c: NSColor) -> NSColor {
        guard let s = c.usingColorSpace(.sRGB) else { return c }
        var h: CGFloat = 0, sat: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        s.getHue(&h, saturation: &sat, brightness: &b, alpha: &a)
        return NSColor(hue: h, saturation: sat, brightness: max(0.45, min(0.92, b)), alpha: 1)
    }

    /// The icon's most characteristic colour: the average of its saturated, opaque pixels.
    private static func dominantColor(of image: NSImage) -> NSColor? {
        let side = 24
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        var r: CGFloat = 0, g: CGFloat = 0, bl: CGFloat = 0, n: CGFloat = 0
        for y in 0..<side { for x in 0..<side {
            guard let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.6 else { continue }
            var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0, a: CGFloat = 0
            c.usingColorSpace(.sRGB)?.getHue(&h, saturation: &s, brightness: &v, alpha: &a)
            guard s > 0.25, v > 0.25 else { continue }
            r += c.redComponent; g += c.greenComponent; bl += c.blueComponent; n += 1
        } }
        guard n > 8 else { return nil }
        return NSColor(srgbRed: r / n, green: g / n, blue: bl / n, alpha: 1)
    }

    /// A drawn badge for agents with no app on this Mac.
    private static func glyph(_ symbol: String, color: NSColor) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold).applying(.init(paletteColors: [color]))
        return NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
            ?? NSImage(size: NSSize(width: 16, height: 16))
    }
}

extension NSColor {
    /// The same colour with its hue turned by `amount` (0...1 is a full turn).
    func shiftedHue(by amount: Double) -> NSColor {
        guard let c = usingColorSpace(.sRGB) else { return self }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return NSColor(hue: (h + CGFloat(amount)).truncatingRemainder(dividingBy: 1), saturation: s, brightness: b, alpha: a)
    }

    func isClose(to other: NSColor) -> Bool {
        guard let a = usingColorSpace(.sRGB), let b = other.usingColorSpace(.sRGB) else { return false }
        return abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent) < 0.08
    }
}
