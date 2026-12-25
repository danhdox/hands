import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// One capture. Image pixels <-> global screen points (top-left origin, CoreGraphics space).
/// `bounds` is the captured area: a whole display, or a single window.
struct Shot {
    let url: URL
    let pixelSize: CGSize
    let bounds: CGRect
    var windowOnly = false

    func toGlobal(_ p: CGPoint) -> CGPoint {
        CGPoint(x: bounds.minX + p.x / pixelSize.width * bounds.width,
                y: bounds.minY + p.y / pixelSize.height * bounds.height)
    }

    func rectToGlobal(_ r: CGRect) -> CGRect {
        let o = toGlobal(r.origin)
        return CGRect(x: o.x, y: o.y,
                      width: r.width / pixelSize.width * bounds.width,
                      height: r.height / pixelSize.height * bounds.height)
    }

    func rectToImage(_ r: CGRect) -> CGRect {
        CGRect(x: (r.minX - bounds.minX) / bounds.width * pixelSize.width,
               y: (r.minY - bounds.minY) / bounds.height * pixelSize.height,
               width: r.width / bounds.width * pixelSize.width,
               height: r.height / bounds.height * pixelSize.height)
    }
}

/// A window on any desktop, from the window server's list.
struct WindowInfo {
    let id: CGWindowID
    let pid: pid_t
    let app: String
    let title: String
    let frame: CGRect      // global points, top-left origin
    let onScreen: Bool     // on the current desktop (may still be covered)
}

enum Windows {
    /// The app whose window hides this one at a point, or nil if it can be seen there.
    static func covering(_ id: CGWindowID, pid: pid_t, at p: CGPoint) -> String? {
        guard let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements], id) as? [[String: Any]] else { return nil }
        for w in above {
            // Ordinary windows only: overlays and the menu bar sit on other layers and are mostly see-through.
            guard w[kCGWindowLayer as String] as? Int == 0, let owner = w[kCGWindowOwnerPID as String] as? pid_t, owner != pid, owner != getpid(),
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            if CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0).contains(p) {
                return w[kCGWindowOwnerName as String] as? String ?? "another window"
            }
        }
        return nil
    }

    /// Ordinary app windows on every desktop, front to back for the current one.
    static func all() -> [WindowInfo] {
        let me = getpid()
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var out: [WindowInfo] = []
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat]
            else { continue }
            let frame = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            guard frame.width >= 160, frame.height >= 100 else { continue }
            let alpha = w[kCGWindowAlpha as String] as? Double ?? 1
            guard alpha > 0.05 else { continue }
            let app = w[kCGWindowOwnerName as String] as? String ?? "?"
            let title = w[kCGWindowName as String] as? String ?? ""
            if NSRunningApplication(processIdentifier: pid)?.activationPolicy != .regular { continue }
            out.append(WindowInfo(id: id, pid: pid, app: app, title: title, frame: frame,
                                  onScreen: w[kCGWindowIsOnscreen as String] as? Bool ?? false))
        }
        // Apps keep invisible untitled helper windows; a real window is one accessibility knows about.
        var axFrames: [pid_t: [CGRect]] = [:]
        return out.filter { w in
            guard w.title.isEmpty else { return true }
            if axFrames[w.pid] == nil { axFrames[w.pid] = AXSnapshot.windowFrames(pid: w.pid) }
            return axFrames[w.pid]!.contains { abs($0.minX - w.frame.minX) < 6 && abs($0.minY - w.frame.minY) < 6 && abs($0.width - w.frame.width) < 6 }
        }
    }

    /// One window by id, read straight from the window server (fast, unlike a walk over `all()`).
    static func find(_ id: CGWindowID) -> WindowInfo? {
        guard let w = LiveFeed.describe(id), (w[kCGWindowLayer as String] as? Int) == 0,
              let pid = w[kCGWindowOwnerPID as String] as? pid_t,
              let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
        return WindowInfo(id: id, pid: pid, app: w[kCGWindowOwnerName as String] as? String ?? "?",
                          title: w[kCGWindowName as String] as? String ?? "",
                          frame: CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0),
                          onScreen: w[kCGWindowIsOnscreen as String] as? Bool ?? false)
    }

    /// The front window of an app (on the current desktop when it has one there).
    static func front(of pid: pid_t) -> WindowInfo? {
        let mine = all().filter { $0.pid == pid }
        return mine.first { $0.onScreen } ?? mine.first
    }

    /// True when the window is the frontmost one of the app in front, so a display
    /// capture shows it (plus its menus and popovers) unobstructed.
    static func isFrontmost(_ w: WindowInfo) -> Bool {
        guard w.onScreen, NSWorkspace.shared.frontmostApplication?.processIdentifier == w.pid else { return false }
        return front(of: w.pid)?.id == w.id
    }
}

enum ScreenGrabber {
    static var permitted: Bool { CGPreflightScreenCaptureAccess() }

    static func displayUnderMouse() -> CGDirectDisplayID {
        let loc = CGEvent(source: nil)?.location ?? .zero
        var id = CGMainDisplayID()
        var count: UInt32 = 0
        CGGetDisplaysWithPoint(loc, 1, &id, &count)
        return count > 0 ? id : CGMainDisplayID()
    }

    private static func content(onScreenOnly: Bool) async throws -> SCShareableContent {
        do {
            return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: onScreenOnly)
        } catch {
            throw HandsError.message("Hands needs Screen Recording permission (System Settings → Privacy & Security → Screen & System Audio Recording).")
        }
    }

    /// Captures a display (the one containing `point`, else the one under the mouse), leaving out Hands' own windows.
    static func capture(displayAt point: CGPoint? = nil, maxLongEdge: CGFloat = 1568) async throws -> Shot {
        var displayID = displayUnderMouse()
        if let point {
            var id = CGMainDisplayID(), count: UInt32 = 0
            CGGetDisplaysWithPoint(point, 1, &id, &count)
            if count > 0 { displayID = id }
        }
        let content = try await content(onScreenOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw HandsError.message("No display found to capture.")
        }
        let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
        let bounds = CGDisplayBounds(display.displayID)
        let image = try await grab(filter, size: bounds.size, maxLongEdge: maxLongEdge, cursor: true)
        return Shot(url: try save(image), pixelSize: CGSize(width: image.width, height: image.height), bounds: bounds)
    }

    /// Pixels per point for a capture. Models scale pictures past about 1.2 million pixels down before reading
    /// them, so a bigger one only costs time. Never fewer pixels than the screen's own points, or small text blurs.
    static func scale(for size: CGSize, maxLongEdge: CGFloat) -> CGFloat {
        let most = min(maxLongEdge / max(size.width, size.height, 1), 2)
        return min(most, max(1, (1_200_000 / max(size.width * size.height, 1)).squareRoot()))
    }

    /// Part of a window (global points) at the sharpest the screen can give, for text too small to read in a whole look.
    static func zoom(window id: CGWindowID, to area: CGRect) async throws -> URL {
        let (image, bounds) = try await oneOff(window: id, maxLongEdge: 8192, full: true)
        let k = CGFloat(image.width) / bounds.width
        let part = CGRect(x: (area.minX - bounds.minX) * k, y: (area.minY - bounds.minY) * k, width: area.width * k, height: area.height * k)
            .integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !part.isEmpty, let crop = image.cropping(to: part) else { throw HandsError.message("That area is outside the window.") }
        return try save(crop)
    }

    /// Captures one window by itself, even when it's covered or on another desktop.
    static func capture(window id: CGWindowID, maxLongEdge: CGFloat = 1568) async throws -> Shot {
        if let (image, bounds) = await LiveFeed.frame(window: id, maxLongEdge: maxLongEdge) {
            return Shot(url: try save(image), pixelSize: CGSize(width: image.width, height: image.height),
                        bounds: bounds, windowOnly: true)
        }
        let (image, bounds) = try await oneOff(window: id, maxLongEdge: maxLongEdge)
        return Shot(url: try save(image), pixelSize: CGSize(width: image.width, height: image.height),
                    bounds: bounds, windowOnly: true)
    }

    /// ScreenCaptureKit takes 100-250 ms to list the windows it can capture, longer than the capture
    /// itself, and a covered window (the usual case for background work) is captured several times per
    /// click. So the filter for a window is kept: it follows the window as it moves and resizes, and is
    /// looked up again if a capture with it fails.
    private static let filterLock = NSLock()
    private static var filters: [CGWindowID: SCContentFilter] = [:]

    /// One capture of a window by itself, with its bounds now (global points).
    private static func oneOff(window id: CGWindowID, maxLongEdge: CGFloat, full: Bool = false) async throws -> (CGImage, CGRect) {
        if let filter = filterLock.withLock({ filters[id] }) {
            if let frame = LiveFeed.bounds(of: id)?.frame, frame.width >= 1, frame.height >= 1,
               let image = try? await grab(filter, size: frame.size, maxLongEdge: maxLongEdge, cursor: false, attempts: 1, full: full) {
                return (image, frame)
            }
            filterLock.withLock { filters[id] = nil }
        }
        let content = try await content(onScreenOnly: false)
        guard let w = content.windows.first(where: { $0.windowID == id }) else {
            throw HandsError.message("That window has closed.")
        }
        let filter = SCContentFilter(desktopIndependentWindow: w)
        let image = try await grab(filter, size: w.frame.size, maxLongEdge: maxLongEdge, cursor: false, full: full)
        filterLock.withLock {
            if filters.count >= 24 { filters.removeAll() }
            filters[id] = filter
        }
        return (image, w.frame)
    }

    /// A window's image in memory (not saved), with its bounds, for before/after comparisons.
    static func image(window id: CGWindowID) async throws -> (CGImage, CGRect) {
        if let live = await LiveFeed.frame(window: id) { return live }
        return try await oneOff(window: id, maxLongEdge: 1200)
    }

    /// How much of a region (global points) changed between two captures of the same window, 0...1:
    /// the share of sample cells that differ. Identical renders give exactly 0, so even a small
    /// change (a button's label) registers, while it isn't averaged away over a large region.
    static func change(_ a: (CGImage, CGRect), _ b: (CGImage, CGRect), around p: CGPoint, radius: CGFloat = 40) -> Double {
        let n = 64
        func pixels(_ s: (CGImage, CGRect)) -> [UInt8] {
            let (img, bounds) = s
            let sx = CGFloat(img.width) / bounds.width, sy = CGFloat(img.height) / bounds.height
            let r = CGRect(x: (p.x - radius - bounds.minX) * sx, y: (p.y - radius - bounds.minY) * sy, width: 2 * radius * sx, height: 2 * radius * sy)
                .intersection(CGRect(x: 0, y: 0, width: img.width, height: img.height))
            var buf = [UInt8](repeating: 0, count: n * n * 4)
            guard !r.isEmpty, let crop = img.cropping(to: r),
                  let ctx = CGContext(data: &buf, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return buf }
            ctx.interpolationQuality = .low
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: n, height: n))
            return buf
        }
        let x = pixels(a), y = pixels(b)
        var changed = 0
        for c in 0..<(n * n) {
            var d = 0
            for k in 0..<3 { d += abs(Int(x[c * 4 + k]) - Int(y[c * 4 + k])) }
            if d > 24 { changed += 1 }
        }
        return Double(changed) / Double(n * n)
    }

    private static func grab(_ filter: SCContentFilter, size: CGSize, maxLongEdge: CGFloat, cursor: Bool, attempts: Int = 3, full: Bool = false) async throws -> CGImage {
        let scale = full ? min(maxLongEdge / max(size.width, size.height), 2) : scale(for: size, maxLongEdge: maxLongEdge)
        let config = SCStreamConfiguration()
        config.width = max(1, Int((size.width * scale).rounded()))
        config.height = max(1, Int((size.height * scale).rounded()))
        config.showsCursor = cursor
        config.scalesToFit = true
        config.ignoreShadowsSingleWindow = true
        var lastError: Error?
        for attempt in 0..<attempts {
            do {
                return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            } catch {
                lastError = error
                if attempt < attempts - 1 { try? await Task.sleep(nanoseconds: UInt64(180_000_000 * (attempt + 1))) }
            }
        }
        throw lastError ?? HandsError.message("Screen capture failed.")
    }

    /// Writes the capture as JPEG. Each agent keeps only its latest few captures.
    static func save(_ image: CGImage) throws -> URL {
        let dir = Config.shotsDir
        if let old = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.creationDateKey]) {
            let shots = old.filter { $0.lastPathComponent.hasPrefix("shot-") }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for f in shots.dropLast(12) { try? FileManager.default.removeItem(at: f) }
        }
        let url = dir.appendingPathComponent("shot-\(Int(Date().timeIntervalSince1970 * 1000))-\(Int.random(in: 0..<1000)).jpg")
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw HandsError.message("Couldn't write the screenshot.")
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw HandsError.message("Couldn't write the screenshot.") }
        return url
    }

    static func deleteShots() {
        if let old = try? FileManager.default.contentsOfDirectory(at: Config.shotsDir, includingPropertiesForKeys: nil) {
            for f in old { try? FileManager.default.removeItem(at: f) }
        }
    }
}
