import AppKit
import CoreImage
import ScreenCaptureKit

/// Live video of the windows agents work in. Instead of asking the window server for a fresh
/// screenshot every time (a content lookup plus a capture, 150-400 ms each), Hands keeps a small
/// ScreenCaptureKit stream open per window and reads its latest frame, so a look, a click's
/// before/after check and the wait for a window to settle cost a few milliseconds. This is the
/// same idea that makes OpenAI's Skydive feel real time (it watches a video feed, not screenshots),
/// and it serves every agent: Hands' own and any MCP client calling hands_look / hands_act.
///
/// Streams only run for windows on the current desktop (other desktops aren't redrawn, so a frame
/// there could be stale: those keep using one-off captures), stop after 20 s without use, and at
/// most six run at once.
final class LiveFeed: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private static let registry = NSLock()
    private static var feeds: [CGWindowID: LiveFeed] = [:]
    private static let ci = CIContext(options: [.cacheIntermediates: false])
    private static var reaper: DispatchSourceTimer?
    private static let maxFeeds = 6

    let windowID: CGWindowID
    private let queue = DispatchQueue(label: "hands.livefeed")
    private let lock = NSLock()
    private var stream: SCStream?
    private var starting: Task<Bool, Never>?
    private var buffer: CVPixelBuffer?
    private var frameAt = Date.distantPast
    private var size = CGSize.zero          // window size (points) the stream is set up for
    private var lastUsed = Date()
    private var dead = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private init(windowID: CGWindowID) { self.windowID = windowID }

    /// The window's latest frame and its current bounds, or nil when a one-off capture should be used
    /// (feed turned off, window on another desktop, just resized, no frame yet).
    static func frame(window id: CGWindowID, maxLongEdge: CGFloat = 1568) async -> (CGImage, CGRect)? {
        guard Config.liveFeed, let info = bounds(of: id), info.onScreen,
              info.frame.width >= 40, info.frame.height >= 40, !covered(id, frame: info.frame) else { return nil }
        guard let feed = feed(for: id) else { return nil }
        return await feed.latest(size: info.frame.size, bounds: info.frame, maxLongEdge: maxLongEdge)
    }

    /// Starts a window's stream ahead of the first look (when an agent picks a window).
    static func warm(window id: CGWindowID) {
        Task.detached { _ = await frame(window: id) }
    }

    static func stopAll() {
        let all = registry.withLock { () -> [LiveFeed] in defer { feeds = [:] }; return Array(feeds.values) }
        for f in all { f.stop() }
    }

    private static func feed(for id: CGWindowID) -> LiveFeed? {
        registry.withLock {
            if let f = feeds[id], !f.isDead { f.touch(); return f }
            guard feeds.count < maxFeeds else { return nil }
            let f = LiveFeed(windowID: id)
            feeds[id] = f
            startReaper()
            return f
        }
    }

    private static func startReaper() {
        guard reaper == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler {
            let idle = registry.withLock { () -> [LiveFeed] in
                let old = feeds.values.filter { $0.isDead || $0.idleFor > 20 }
                for f in old { feeds[f.windowID] = nil }
                if feeds.isEmpty { reaper?.cancel(); reaper = nil }
                return old
            }
            for f in idle { f.stop() }
        }
        reaper = t
        t.resume()
    }

    /// True when another app's window overlaps this one. Apps stop redrawing hidden parts of their
    /// windows, so a covered window's stream can lag behind; those keep using one-off captures.
    static func covered(_ id: CGWindowID, frame: CGRect) -> Bool {
        guard let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements], id) as? [[String: Any]] else { return true }
        let me = getpid()
        for w in above {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            let overlap = r.intersection(frame)
            if !overlap.isNull, overlap.width > 4, overlap.height > 4 { return true }
        }
        return false
    }

    /// One window's entry in the window server's list (fast: no walk over every window).
    static func describe(_ id: CGWindowID) -> [String: Any]? {
        var raw: UnsafeRawPointer? = UnsafeRawPointer(bitPattern: UInt(id))
        guard let ids = CFArrayCreate(nil, &raw, 1, nil) else { return nil }
        return (CGWindowListCreateDescriptionFromArray(ids) as? [[String: Any]])?.first
    }

    /// A window's bounds (global points, top-left origin) and whether it's on the current desktop.
    static func bounds(of id: CGWindowID) -> (frame: CGRect, onScreen: Bool)? {
        guard let w = describe(id), let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
        let frame = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
        return (frame, w[kCGWindowIsOnscreen as String] as? Bool ?? false)
    }

    private var isDead: Bool { lock.withLock { dead } }
    private var idleFor: TimeInterval { lock.withLock { Date().timeIntervalSince(lastUsed) } }
    private func touch() { lock.withLock { lastUsed = Date() } }

    private func latest(size now: CGSize, bounds: CGRect, maxLongEdge: CGFloat) async -> (CGImage, CGRect)? {
        guard await ensureStarted(size: now, maxLongEdge: maxLongEdge) else { return nil }
        // Resized since the stream started: reconfigure, and use a one-off capture this time.
        let configured = lock.withLock { size }
        if abs(configured.width - now.width) > 1 || abs(configured.height - now.height) > 1 {
            await reconfigure(size: now, maxLongEdge: maxLongEdge)
            return nil
        }
        if lock.withLock({ buffer == nil }) {
            await withTaskGroup(of: Void.self) { g in
                g.addTask { await self.waitForFrame() }
                g.addTask { try? await Task.sleep(nanoseconds: 450_000_000) }
                await g.next()
                g.cancelAll()
                self.releaseWaiters()
            }
        }
        guard let pb = lock.withLock({ buffer }) else { return nil }
        let image = CIImage(cvPixelBuffer: pb)
        guard let cg = LiveFeed.ci.createCGImage(image, from: image.extent) else { return nil }
        return (cg, bounds)
    }

    private func ensureStarted(size: CGSize, maxLongEdge: CGFloat) async -> Bool {
        let task = lock.withLock { () -> Task<Bool, Never> in
            if let starting { return starting }
            let t = Task { await self.start(size: size, maxLongEdge: maxLongEdge) }
            starting = t
            return t
        }
        return await task.value
    }

    private func configuration(size: CGSize, maxLongEdge: CGFloat) -> SCStreamConfiguration {
        let scale = ScreenGrabber.scale(for: size, maxLongEdge: maxLongEdge)
        let c = SCStreamConfiguration()
        c.width = max(1, Int((size.width * scale).rounded()))
        c.height = max(1, Int((size.height * scale).rounded()))
        c.scalesToFit = true
        c.showsCursor = false
        c.ignoreShadowsSingleWindow = true
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        c.queueDepth = 3
        return c
    }

    private func start(size: CGSize, maxLongEdge: CGFloat) async -> Bool {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            guard let w = content.windows.first(where: { $0.windowID == windowID }) else { markDead(); return false }
            let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: w),
                             configuration: configuration(size: size, maxLongEdge: maxLongEdge), delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await s.startCapture()
            lock.withLock { stream = s; self.size = size }
            NSLog("Hands: live feed on for window %u", windowID)
            return true
        } catch {
            NSLog("Hands: live feed unavailable for window %u: %@", windowID, error.localizedDescription)
            markDead()
            return false
        }
    }

    private func reconfigure(size: CGSize, maxLongEdge: CGFloat) async {
        guard let s = lock.withLock({ stream }) else { return }
        lock.withLock { buffer = nil; self.size = size }
        try? await s.updateConfiguration(configuration(size: size, maxLongEdge: maxLongEdge))
    }

    private func waitForFrame() async {
        await withCheckedContinuation { c in
            let ready = lock.withLock { () -> Bool in
                if buffer != nil { return true }
                waiters.append(c)
                return false
            }
            if ready { c.resume() }
        }
    }

    private func releaseWaiters() {
        let w = lock.withLock { () -> [CheckedContinuation<Void, Never>] in defer { waiters = [] }; return waiters }
        for c in w { c.resume() }
    }

    private func markDead() {
        lock.withLock { dead = true }
        releaseWaiters()
    }

    private func stop() {
        let s = lock.withLock { () -> SCStream? in defer { stream = nil; buffer = nil; dead = true }; return stream }
        releaseWaiters()
        if let s { Task { try? await s.stopCapture() } }
    }

    // MARK: SCStreamOutput / SCStreamDelegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sample) else { return }
        lock.withLock { buffer = pb; frameAt = Date() }
        releaseWaiters()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("Hands: live feed stopped for window %u: %@", windowID, error.localizedDescription)
        markDead()
        lock.withLock { self.stream = nil; buffer = nil }
    }
}
