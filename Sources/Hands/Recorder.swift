import AppKit
import CoreImage
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Developer: `Hands --record <dir> --apps "Calculator,Finder" [--fps 12]` records only those apps'
/// windows and Hands' own (every agent's pointer, bubble and pill) on the display holding the first
/// app's window, as numbered JPEG frames, until `<dir>/stop` exists. Nothing else on screen is
/// captured, so evidence films never show the user's other windows. Apps that start during the
/// recording (a second Hands running a task) are picked up within a second.
enum EvidenceRecorder {
    static func run(dir: String, fps: Double, apps: [String], desktop: Bool = false, titles: [String] = []) -> Never {
        let out = URL(fileURLWithPath: dir)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let wanted = Set(apps.map { $0.lowercased() } + ["hands"])
        let writer = FrameWriter(dir: out)
        Task {
            do {
                func filter() async throws -> (SCContentFilter, SCDisplay) {
                    let content = try await SCShareableContent.excludingDesktopWindows(!desktop, onScreenWindowsOnly: true)
                    // The display holding the biggest on-screen window of the named apps (not just the first
                    // listed, which can be a stray panel parked off-screen or on another display).
                    let first = content.windows.filter { w in
                        let n = (w.owningApplication?.applicationName ?? "").lowercased()
                        return n != "hands" && wanted.contains(n) && w.windowLayer == 0 && w.isOnScreen
                            && content.displays.contains { $0.frame.intersects(w.frame) }
                    }.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
                    // The main display whenever one of the named apps has a window there; another display only
                    // when they have none on the main one (so a big window elsewhere never pulls the film away).
                    let mainDisplay = content.displays.first { $0.displayID == CGMainDisplayID() }
                    let onMain = mainDisplay.map { m in content.windows.contains { w in
                        let n = (w.owningApplication?.applicationName ?? "").lowercased()
                        return n != "hands" && wanted.contains(n) && w.windowLayer == 0 && w.isOnScreen && m.frame.intersects(w.frame)
                    } } ?? false
                    let display = (onMain ? mainDisplay : nil)
                        ?? first.flatMap { f in content.displays.first { $0.frame.intersects(f.frame) } }
                        ?? mainDisplay ?? content.displays[0]
                    // --desktop: the wallpaper too (only its window, not the Dock, menu bar or desktop icons),
                    // so the film shows a real Mac instead of windows floating on black.
                    let windows = content.windows.filter { w in
                        let n = (w.owningApplication?.applicationName ?? "").lowercased()
                        if n == "hands" { return true }
                        // --titles: only those windows of the named apps (keeps other windows of the same app out of the film).
                        if wanted.contains(n) {
                            return titles.isEmpty || titles.contains { (w.title ?? "").localizedCaseInsensitiveContains($0) }
                        }
                        return desktop && w.windowLayer < -1000 && (n == "wallpaper" || n == "dock")
                            && w.frame.width >= display.frame.width * 0.9
                    }
                    return (SCContentFilter(display: display, including: windows), display)
                }
                let (f, display) = try await filter()
                let cfg = SCStreamConfiguration()
                cfg.width = display.width * 2
                cfg.height = display.height * 2
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
                cfg.showsCursor = false
                let stream = SCStream(filter: f, configuration: cfg, delegate: nil)
                try stream.addStreamOutput(writer, type: .screen, sampleHandlerQueue: DispatchQueue(label: "record"))
                try await stream.startCapture()
                print("recording display \(display.displayID) for \(wanted.sorted())")
                fflush(stdout)
                writer.start(fps: fps)
                var tick = 0
                while !FileManager.default.fileExists(atPath: out.appendingPathComponent("stop").path) {
                    try await Task.sleep(nanoseconds: 250_000_000)
                    tick += 1
                    if tick % 4 == 0, let (nf, _) = try? await filter() { try? await stream.updateContentFilter(nf) }
                }
                try await stream.stopCapture()
                writer.stop()
                print("frames \(writer.count)")
                exit(0)
            } catch {
                print("error \(error.localizedDescription)")
                exit(1)
            }
        }
        NSApplication.shared.run()
        exit(0)
    }

    /// Writes the latest frame at a steady rate, so still moments keep real time in the film.
    final class FrameWriter: NSObject, SCStreamOutput, @unchecked Sendable {
        private let dir: URL
        private let ctx = CIContext()
        private let lock = NSLock()
        private var latest: CGImage?
        private var timer: DispatchSourceTimer?
        private(set) var count = 0

        init(dir: URL) { self.dir = dir }

        func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen, let pb = sb.imageBuffer else { return }
            let image = CIImage(cvPixelBuffer: pb)
            guard let cg = ctx.createCGImage(image, from: image.extent) else { return }
            lock.withLock { latest = cg }
        }

        func start(fps: Double) {
            let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "record.write"))
            t.schedule(deadline: .now(), repeating: 1 / fps)
            t.setEventHandler { [weak self] in self?.write() }
            t.resume()
            timer = t
        }

        func stop() { timer?.cancel() }

        private func write() {
            guard let img = lock.withLock({ latest }) else { return }
            let url = dir.appendingPathComponent(String(format: "f%06d.jpg", count)) as CFURL
            if let d = CGImageDestinationCreateWithURL(url, UTType.jpeg.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(d, img, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
                CGImageDestinationFinalize(d)
            }
            count += 1
        }
    }
}
