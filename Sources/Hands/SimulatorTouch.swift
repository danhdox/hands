import Foundation
import AppKit
import ImageIO

/// Taps inside an iOS Simulator window (Xcode 27's Device Hub, or the older Simulator app) in the background.
/// The simulator draws its screen itself and exposes no accessibility elements, and it ignores posted mouse
/// events while it is not frontmost, so taps go to the device through SimulatorKit's HID client: the same
/// path the simulator's own window uses. The user's pointer and focus are never touched.
enum SimulatorTouch {
    static func handles(app: String) -> Bool { ["Device Hub", "Simulator"].contains(app) }

    private static var loaded = false
    private static var kit: UnsafeMutableRawPointer?
    private static var clients: [String: AnyObject] = [:]

    private static func load() throws {
        if loaded { return }
        let dev = (try? String(contentsOfFile: "/var/db/xcode_select_link", encoding: .utf8)) ?? ""
        let developer = dev.isEmpty ? "/Applications/Xcode.app/Contents/Developer" : dev
        let shared = URL(fileURLWithPath: developer).deletingLastPathComponent().appendingPathComponent("SharedFrameworks").path
        guard dlopen("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator", RTLD_NOW) != nil,
              let k = dlopen(shared + "/SimulatorKit.framework/SimulatorKit", RTLD_NOW) ?? dlopen("/Applications/Xcode.app/Contents/SharedFrameworks/SimulatorKit.framework/SimulatorKit", RTLD_NOW)
        else { throw HandsError.message("Can't load the iOS Simulator frameworks; is Xcode installed?") }
        kit = k
        loaded = true
    }

    /// The booted device whose name is the window's title ("Hands Demo iPhone" or "Hands Demo iPhone – iOS 26.5").
    private static func device(named title: String) throws -> (AnyObject, CGSize) {
        try load()
        guard let ctxObj = (NSClassFromString("SimServiceContext") as AnyObject?)?
                .perform(NSSelectorFromString("sharedServiceContextForDeveloperDir:error:"),
                         with: "/Applications/Xcode.app/Contents/Developer", with: nil)?.takeUnretainedValue(),
              let set = ctxObj.perform(NSSelectorFromString("defaultDeviceSetWithError:"), with: nil)?.takeUnretainedValue(),
              let devices = set.value(forKey: "devices") as? [AnyObject]
        else { throw HandsError.message("Can't reach the iOS Simulator service.") }
        let booted = devices.filter { ($0.value(forKey: "stateString") as? String) == "Booted" }
        let name = { (d: AnyObject) in d.value(forKey: "name") as? String ?? "" }
        guard let d = booted.first(where: { title == name($0) || title.hasPrefix(name($0) + " ") })
                ?? (booted.count == 1 ? booted.first : nil)
        else { throw HandsError.message("No booted simulator named \"\(title)\".") }
        let type = d.value(forKey: "deviceType") as AnyObject?
        let px = (type?.value(forKey: "mainScreenSize") as? NSValue)?.sizeValue ?? CGSize(width: 1206, height: 2622)
        let scale = (type?.value(forKey: "mainScreenScale") as? NSNumber)?.doubleValue ?? 3
        return (d, CGSize(width: px.width / scale, height: px.height / scale))
    }

    /// Where the device screen sits in the window screenshot. The simulator centres it; its width is read
    /// from the black bezel on a row below the side buttons.
    static func screenRect(shot: Shot, points: CGSize) -> CGRect {
        let w = shot.pixelSize.width, h = shot.pixelSize.height
        var width = w * 0.841
        if let src = CGImageSourceCreateWithURL(shot.url as CFURL, nil),
           let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
           let data = img.dataProvider?.data, let p = CFDataGetBytePtr(data) {
            let bpr = img.bytesPerRow, bpp = img.bitsPerPixel / 8, iw = img.width
            let sx = Double(iw) / w
            let row = Int(h * 0.78 * Double(img.height) / h)
            func lum(_ x: Int) -> Int { let o = row * bpr + x * bpp; return (Int(p[o]) + Int(p[o + 1]) + Int(p[o + 2])) / 3 }
            var x = 0, left: Int?
            while x < iw / 2, lum(x) > 50 { x += 1 }              // window background
            let bezelStart = x
            while x < iw / 2, lum(x) <= 50 { x += 1 }             // bezel
            if x - bezelStart >= 4, x < iw / 2 { left = x }
            if let l = left {
                let found = (Double(iw) - 2 * Double(l)) / sx
                if found > w * 0.6, found < w * 0.97 { width = found }
            }
        }
        let height = width * points.height / points.width
        return CGRect(x: (w - width) / 2, y: (h - height) / 2, width: width, height: height)
    }

    /// Taps (or double-taps) the device at a point given in the window screenshot's pixels.
    static func tap(windowTitle: String, shot: Shot, x: Double, y: Double, double: Bool) throws -> String {
        let (dev, pts) = try device(named: windowTitle)
        let r = screenRect(shot: shot, points: pts)
        guard r.contains(CGPoint(x: x, y: y)) else {
            throw HandsError.message("That point is outside the simulator's screen (screen is x \(Int(r.minX))–\(Int(r.maxX)), y \(Int(r.minY))–\(Int(r.maxY)) in the screenshot).")
        }
        var p = CGPoint(x: (x - r.minX) / r.width * pts.width, y: (y - r.minY) / r.height * pts.height)
        let udid = (dev.value(forKey: "UDID") as? NSUUID)?.uuidString ?? windowTitle
        let client: AnyObject
        if let c = clients[udid] { client = c } else {
            guard let cls = NSClassFromString("SimulatorKit.SimDeviceLegacyHIDClient") as? NSObject.Type,
                  let alloc = cls.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
                  let made = alloc.perform(NSSelectorFromString("initWithDevice:error:"), with: dev, with: nil)?.takeRetainedValue()
            else { throw HandsError.message("Couldn't connect to the simulator's touch input.") }
            clients[udid] = made; client = made
        }
        typealias MouseFn = @convention(c) (UnsafeMutablePointer<CGPoint>, UnsafeMutablePointer<CGPoint>?, UInt32, UInt, CGSize, UInt32) -> UnsafeMutableRawPointer?
        typealias SendFn = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer, Bool, AnyObject?, AnyObject?) -> Void
        guard let sym = dlsym(kit, "IndigoHIDMessageForMouseNSEvent") else { throw HandsError.message("This Xcode has no simulator touch input.") }
        let mouse = unsafeBitCast(sym, to: MouseFn.self)
        let sel = NSSelectorFromString("sendWithMessage:freeWhenDone:completionQueue:completion:")
        guard let imp = (client as? NSObject)?.method(for: sel) else { throw HandsError.message("Simulator touch input changed in this Xcode.") }
        let send = unsafeBitCast(imp, to: SendFn.self)
        for _ in 0..<(double ? 2 : 1) {
            for type in [UInt(1), UInt(2)] {                       // touch down, touch up
                guard let m = mouse(&p, nil, 0x32, type, pts, 0) else { throw HandsError.message("Couldn't build the tap.") }
                send(client, sel, m, true, nil, nil)
                usleep(60_000)
            }
            usleep(80_000)
        }
        return "tapped the simulator at (\(Int(p.x)), \(Int(p.y))) pt"
    }
}
