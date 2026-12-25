import XCTest
import Network

/// Hands' side of the iPhone: a UI-test runner that stays open and carries out one JSON request per
/// connection (one line in, one line out). It taps, swipes and reads the accessibility tree of any app
/// on the phone, so the Mac's pointer, keyboard and focus are never involved.
/// Every request must carry the token Hands generated when it started this run.
final class HandsRunner: XCTestCase {
    private var app: XCUIApplication?
    private var bundle = ""
    private var token = ""
    private var issue: String?
    private var listener: NWListener?
    private var done = false
    private var heard = Date()

    struct Fail: Error { let text: String }

    override func setUp() { continueAfterFailure = true }

    /// XCTest reports a failed tap as a test failure. Keep the runner alive and hand the text back instead.
    override func record(_ i: XCTIssue) { issue = i.compactDescription }

    func testServe() throws {
        let env = ProcessInfo.processInfo.environment
        token = env["HANDS_TOKEN"] ?? ""
        guard token.count >= 32, let port = env["HANDS_PORT"].flatMap(UInt16.init), let p = NWEndpoint.Port(rawValue: port) else {
            throw XCTSkip("Started without Hands; nothing to serve.")
        }
        Self.skipQuiescence()
        let l = try NWListener(using: .tcp, on: p)
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.start(queue: .main)
        listener = l
        // Hands pings every 25 seconds. If it goes quiet (it quit, or the Mac went to sleep), leave rather than hold the phone.
        while !done, Date().timeIntervalSince(heard) < 120 { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.5)) }
        l.cancel()
    }

    /// XCTest waits for an app to go quiet before each step. A feed that plays video never does.
    private static func skipQuiescence() {
        guard let cls = NSClassFromString("XCUIApplicationProcess") else { return }
        var n: UInt32 = 0
        guard let list = class_copyMethodList(cls, &n) else { return }
        defer { free(list) }
        for i in 0..<Int(n) {
            let sel = method_getName(list[i]), name = NSStringFromSelector(sel)
            guard name.hasPrefix("waitForQuiescence") else { continue }
            let args = name.filter { $0 == ":" }.count
            if args == 1 { method_setImplementation(list[i], imp_implementationWithBlock({ _, _ in } as @convention(block) (AnyObject, Bool) -> Void)) }
            if args == 2 { method_setImplementation(list[i], imp_implementationWithBlock({ _, _, _ in } as @convention(block) (AnyObject, Bool, Bool) -> Void)) }
        }
    }

    // MARK: Connection

    private func accept(_ c: NWConnection) {
        guard case let .hostPort(host, _) = c.endpoint, Self.allowed(host) else { c.cancel(); return }
        c.start(queue: .main)
        read(c, Data())
    }

    /// Only this Mac: loopback (simulator) or the private developer tunnel (fd00::/8). Never plain Wi-Fi:
    /// a home router can hand out fd addresses too, so one from a network the phone's Wi-Fi or mobile data is on is refused.
    static func allowed(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let a): return a.rawValue.first == 127
        case .ipv6(let a):
            if a.isLoopback { return true }
            if let v4 = a.asIPv4 { return v4.rawValue.first == 127 }
            let b = [UInt8](a.rawValue)
            return b.count == 16 && b[0] == 0xfd && !publicNetworks().contains(Array(b[0..<8]))
        default: return false
        }
    }

    /// The first 64 bits of each IPv6 network on Wi-Fi (en0), mobile data and peer-to-peer Wi-Fi.
    private static func publicNetworks() -> Set<[UInt8]> {
        var out = Set<[UInt8]>(), list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return out }
        defer { freeifaddrs(list) }
        var p = list
        while let i = p {
            defer { p = i.pointee.ifa_next }
            let name = String(cString: i.pointee.ifa_name)
            guard name == "en0" || ["pdp_ip", "awdl", "llw", "ap"].contains(where: name.hasPrefix),
                  let sa = i.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET6) else { continue }
            let addr = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            out.insert(withUnsafeBytes(of: addr) { Array($0.prefix(8)) })
        }
        return out
    }

    private func read(_ c: NWConnection, _ sofar: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] d, _, end, err in
            guard let self else { return }
            var all = sofar
            if let d { all.append(d) }
            guard let nl = all.firstIndex(of: 0x0A) else {
                if end || err != nil || all.count > 1 << 20 { c.cancel() } else { self.read(c, all) }
                return
            }
            let req = (try? JSONSerialization.jsonObject(with: all[..<nl])) as? [String: Any] ?? [:]
            var out = (try? JSONSerialization.data(withJSONObject: self.handle(req))) ?? Data("{}".utf8)
            out.append(0x0A)
            c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
        }
    }

    private func handle(_ r: [String: Any]) -> [String: Any] {
        guard r["token"] as? String == token else { return ["error": "Wrong token."] }
        heard = Date()
        issue = nil
        do {
            var out = try perform(r)
            if let issue { out["error"] = issue }
            return out
        } catch let f as Fail { return ["error": f.text] }
        catch { return ["error": error.localizedDescription] }
    }

    // MARK: Steps

    private func current() throws -> XCUIApplication {
        guard let app else { throw Fail(text: "No app is open yet. Start with {\"type\":\"open\",\"app\":\"com.apple.Preferences\"}.") }
        return app
    }

    /// A step meant for the open app must not land on whatever replaced it: the Lock Screen, or another app.
    /// And XCTest takes more than a minute to give up reading an app that isn't in front, so that is never tried.
    private func gone() -> String? {
        guard let app, app.state != .runningForeground else { return nil }
        return "\(bundle) is no longer in front. If the iPhone locked, ask the user to unlock it and to keep it awake (Settings > Display & Brightness > Auto-Lock). Then open the app again; open com.apple.springboard for the Home Screen."
    }

    private func perform(_ r: [String: Any]) throws -> [String: Any] {
        let label = r["label"] as? String
        if ["tap", "set", "scroll_to", "expect", "swipe", "type"].contains(r["type"] as? String ?? ""), let gone = gone() { throw Fail(text: gone) }
        let blocked = Set((r["blocked"] as? [String] ?? []).map { $0.lowercased() })
        let confirmed = r["confirmed"] as? Bool == true
        switch r["type"] as? String ?? "" {
        case "ping": return ["text": "ok"]
        case "quit": done = true; return ["text": "bye"]
        case "home":
            XCUIDevice.shared.press(.home)
            // Wait until the app has really left, so the next step can tell that it has.
            for _ in 0..<20 where app != nil && app?.state == .runningForeground && bundle != "com.apple.springboard" { usleep(150_000) }
            return ["text": "went to the Home Screen"]
        case "open":
            guard let id = r["app"] as? String, id.contains(".") else { throw Fail(text: "Give the app's bundle id.") }
            let a = XCUIApplication(bundleIdentifier: id)
            if r["restart"] as? Bool == true { a.launch() } else { a.activate() }
            guard a.wait(for: .runningForeground, timeout: 10) else { throw Fail(text: "\(id) didn't open. Is it installed, and is the phone unlocked?") }
            app = a; bundle = id
            settle()
            return ["text": "opened \(id)"]
        case "look":
            var out: [String: Any] = ["app": bundle]
            if let gone = gone() { out["note"] = gone } else if app != nil {
                let (nodes, screen) = try tree()
                out["screen"] = [screen.width, screen.height]
                out["nodes"] = nodes.map { $0.json }
            }
            if r["image"] as? Bool == true {
                out["image"] = XCUIScreen.main.screenshot().image.jpegData(compressionQuality: 0.6)?.base64EncodedString() ?? ""
            }
            return out
        case "tap":
            let p: CGPoint, name: String
            if let label {
                let n = try bring(label, r)
                p = CGPoint(x: n.frame.midX, y: n.frame.midY); name = "\"\(n.label)\""
            } else if let x = r["x"] as? Double, let y = r["y"] as? Double {
                p = CGPoint(x: x, y: y); name = "(\(Int(x)), \(Int(y)))"
            } else { throw Fail(text: "Give a label, or x and y.") }
            try guardTap(p, blocked, confirmed)
            let before = Self.signature(try tree().0)
            let c = try coordinate(p)
            if let s = r["seconds"] as? Double, s > 0 { c.press(forDuration: min(s, 5)) } else { c.tap() }
            for _ in 0..<6 {
                if let now = try? tree().0, Self.signature(now) != before { settle(); return ["text": "tapped \(name)"] }
                usleep(150_000)
            }
            if let gone = gone() { return ["text": "tapped \(name). Now \(gone)"] }
            return ["text": "tapped \(name) (nothing on screen changed)"]
        case "set":
            guard let label, let want = r["on"] as? Bool else { throw Fail(text: "set needs a label and on (true or false).") }
            var s = try toggle(label, r)
            if s.isOn == want { return ["text": "\"\(label)\" was already \(want ? "on" : "off")"] }
            let p = CGPoint(x: s.frame.maxX - min(26, s.frame.width / 2), y: s.frame.midY)
            try guardTap(p, blocked, confirmed)
            try coordinate(p).tap()
            for _ in 0..<8 {
                usleep(200_000)
                s = try toggle(label, r)
                if s.isOn == want { return ["text": "\"\(label)\" is now \(want ? "on" : "off") (read back: \(s.value))"] }
            }
            throw Fail(text: "Tapped the \"\(label)\" switch but it still reads \(s.value).")
        case "scroll_to":
            guard let label else { throw Fail(text: "scroll_to needs a label.") }
            let n = try bring(label, r)
            return ["text": "\"\(n.label)\" is on screen\(n.value.isEmpty ? "" : " (value \(n.value))")"]
        case "expect":
            guard let label else { throw Fail(text: "expect needs a label.") }
            let end = Date().addingTimeInterval(min(r["seconds"] as? Double ?? 5, 30))
            repeat {
                let (nodes, screen) = try tree()
                if let n = Self.find(label, r, nodes), Self.visible(n.frame, screen) {
                    if let v = r["value"] as? String {
                        // A row's text and its switch share a name: read the one that has a value. A switch reads on or off.
                        let q = label.lowercased()
                        let named = [n] + nodes.filter { ($0.label.lowercased() == q || $0.id.lowercased() == q) && Self.visible($0.frame, screen) }
                        func reads(_ m: Node) -> String { [.switch, .toggle].contains(m.type) ? (m.isOn == true ? "on" : m.isOn == false ? "off" : m.value) : m.value }
                        guard named.contains(where: { $0.value == v || reads($0).lowercased() == v.lowercased() }) else {
                            let shown = named.first { !$0.value.isEmpty } ?? n
                            throw Fail(text: "\"\(label)\" reads \"\(reads(shown))\", expected \"\(v)\".")
                        }
                    }
                    return ["text": "saw \"\(n.label)\""]
                }
                usleep(250_000)
            } while Date() < end
            throw Fail(text: "\"\(label)\" isn't on screen.")
        case "swipe":
            let (_, screen) = try tree()
            let d = r["direction"] as? String ?? "up", f = max(0.1, min(0.7, r["amount"] as? Double ?? 0.5))
            let mid = CGPoint(x: r["x"] as? Double ?? screen.width / 2, y: r["y"] as? Double ?? screen.height * 0.5)
            try swipe(d, f, mid, screen)
            return ["text": "swiped \(d)"]
        case "type":
            guard let text = r["text"] as? String, !text.isEmpty else { throw Fail(text: "Nothing to type.") }
            let (nodes, _) = try tree()
            guard !nodes.contains(where: { $0.type == .secureTextField }) else { throw Fail(text: "There's a password field on this screen, so I won't type here. Ask the user to do it.") }
            guard nodes.contains(where: { $0.type == .keyboard }) else { throw Fail(text: "No keyboard is up. Tap a text field first.") }
            try current().typeText(text)
            return ["text": "typed \"\(text.prefix(60))\""]
        default: throw Fail(text: "Unknown step.")
        }
    }

    private func coordinate(_ p: CGPoint) throws -> XCUICoordinate {
        try current().coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: p.x, dy: p.y))
    }

    /// `up` moves the finger up, which shows what is further down the page.
    private func swipe(_ d: String, _ f: Double, _ mid: CGPoint, _ s: CGSize) throws {
        guard ["up", "down", "left", "right"].contains(d) else { throw Fail(text: "direction is up, down, left or right.") }
        let v = d == "up" || d == "down", half = (v ? s.height : s.width) * f / 2 * (d == "up" || d == "left" ? 1 : -1)
        func pt(_ k: Double) -> CGPoint {
            CGPoint(x: min(max(mid.x + (v ? 0 : k), 8), s.width - 8), y: min(max(mid.y + (v ? k : 0), 60), s.height - 60))
        }
        try coordinate(pt(half)).press(forDuration: 0.02, thenDragTo: coordinate(pt(-half)), withVelocity: .default, thenHoldForDuration: 0.05)
    }

    // MARK: What's on screen

    struct Node {
        let type: XCUIElement.ElementType, label: String, id: String, value: String, frame: CGRect, enabled: Bool, selected: Bool
        var isOn: Bool? { value == "1" ? true : value == "0" ? false : nil }
        var json: [String: Any] {
            var j: [String: Any] = ["type": Node.names[type] ?? "other", "label": label, "frame": [frame.minX, frame.minY, frame.width, frame.height].map { Int($0.rounded()) }]
            if !id.isEmpty && id != label { j["id"] = id }
            if !value.isEmpty { j["value"] = value }
            if !enabled { j["disabled"] = true }
            if selected { j["selected"] = true }
            return j
        }
        static let names: [XCUIElement.ElementType: String] = [
            .button: "button", .staticText: "text", .switch: "switch", .toggle: "switch", .textField: "field", .textView: "field", .secureTextField: "password",
            .searchField: "search", .cell: "cell", .image: "image", .link: "link", .tab: "tab", .alert: "alert", .sheet: "sheet", .slider: "slider",
            .navigationBar: "navbar", .keyboard: "keyboard", .key: "key", .tabBar: "tabbar", .toolbar: "toolbar", .scrollView: "scroll", .table: "table", .collectionView: "list", .picker: "picker", .pickerWheel: "wheel",
        ]
    }

    private func tree() throws -> ([Node], CGSize) {
        if let gone = gone() { throw Fail(text: gone) }
        let root = try current().snapshot()
        var out: [Node] = [], far = 0
        // A long web page has thousands of items off screen. They must not crowd out what is on screen, such as the browser's own bar, which comes last.
        let onScreen = CGRect(origin: .zero, size: root.frame.size)
        func walk(_ s: XCUIElementSnapshot, _ depth: Int) {
            guard depth < 120, out.count < 4500 else { return }
            let value = s.value.map { "\($0)" } ?? ""
            let keep: Set<XCUIElement.ElementType> = [.button, .switch, .toggle, .textField, .textView, .secureTextField, .searchField, .alert, .sheet, .keyboard, .slider, .tabBar, .toolbar]
            let near = s.frame.intersects(onScreen)
            if !near { far += 1 }
            if s.frame.width > 0, s.frame.height > 0, near || far <= 2500, !s.label.isEmpty || !s.identifier.isEmpty || keep.contains(s.elementType) {
                // Never pass on what's in a password field.
                out.append(Node(type: s.elementType, label: s.label, id: s.identifier, value: s.elementType == .secureTextField ? "" : value,
                                frame: s.frame, enabled: s.isEnabled, selected: s.isSelected))
            }
            s.children.forEach { walk($0, depth + 1) }
        }
        root.children.forEach { walk($0, 0) }
        return (out, root.frame.size)
    }

    /// What is on screen and where, to tell whether it changed.
    static func signature(_ nodes: [Node]) -> String { nodes.map { "\($0.label)|\($0.value)|\(Int($0.frame.minX)),\(Int($0.frame.minY))|\($0.selected)" }.joined(separator: "\n") }

    /// Waits (up to 3 seconds) until the page has stopped moving: rows sliding in, a screen pushing across.
    private func settle() {
        var last = ""
        let end = Date().addingTimeInterval(3)
        while Date() < end {
            usleep(250_000)
            let now = (try? tree().0).map(Self.signature) ?? ""
            if !now.isEmpty, now == last { return }
            last = now
        }
    }

    static func visible(_ f: CGRect, _ s: CGSize) -> Bool {
        f.midX > 0 && f.midX < s.width && f.midY > 50 && f.midY < s.height - 30
    }

    /// Whether a bar floating at the bottom (search, tabs, a toolbar) lies over the middle of a control, where the tap would go.
    /// What is in the bar itself isn't covered by it. A search field's glass reaches past the frame it reports.
    static func covered(_ n: Node, _ nodes: [Node], _ s: CGSize) -> Bool {
        let p = CGPoint(x: n.frame.midX, y: n.frame.midY)
        return nodes.contains { b in
            guard [.searchField, .tabBar, .toolbar].contains(b.type), b.frame.midY > s.height * 0.75, b.frame.height < s.height * 0.25 else { return false }
            let glass = b.type == .searchField ? b.frame.insetBy(dx: -14, dy: -14) : b.frame
            return glass.contains(p) && !glass.contains(n.frame)
        }
    }

    /// The best match for a label: exact first, then one that starts with it, then one that contains it.
    static func find(_ label: String, _ r: [String: Any], _ nodes: [Node]) -> Node? {
        let q = label.lowercased()
        let pool = (r["role"] as? String).map { role in nodes.filter { Node.names[$0.type] == role } } ?? nodes
        let tests: [(Node) -> Bool] = [
            { $0.label.lowercased() == q || $0.id.lowercased() == q }, { $0.label.lowercased().hasPrefix(q) }, { $0.label.lowercased().contains(q) },
        ]
        for t in tests {
            let hits = pool.filter(t)
            if let i = r["index"] as? Int, hits.indices.contains(i) { return hits[i] }
            // The smallest one is the control itself, not the row or page around it.
            if let n = hits.min(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) { return n }
        }
        return nil
    }

    /// Finds a label, scrolling to it if it is off screen. Stops when the page stops moving.
    private func bring(_ label: String, _ r: [String: Any]) throws -> Node {
        var last = "", still = 0
        // A long page takes seconds to read each time, and the Mac takes a phone that is silent for 90 seconds as lost.
        let end = Date().addingTimeInterval(40)
        for _ in 0..<25 {
            if Date() > end { throw Fail(text: "Couldn't find \"\(label)\" after scrolling this long page for 40 seconds. Look at the page, and swipe or use its search to get closer.") }
            let (nodes, screen) = try tree()
            let hit = Self.find(label, r, nodes)
            // A row under a floating bar is scrolled clear first; if the page won't move any further, it is tapped where it is.
            let covered = hit.map { Self.covered($0, nodes, screen) } ?? false
            if let hit, Self.visible(hit.frame, screen), !covered || still >= 1 {
                // Only trust a position that holds still, or the tap lands where the control used to be.
                usleep(120_000)
                if let again = Self.find(label, r, try tree().0), again.frame == hit.frame { return again }
                continue
            }
            let sig = Self.signature(nodes)
            still = sig == last ? still + 1 : 0
            if still >= 2 { break }
            last = sig
            let up = hit.map { covered || $0.frame.midY >= screen.height - 30 } ?? (r["direction"] as? String != "down")
            try swipe(up ? "up" : "down", 0.4, CGPoint(x: screen.width / 2, y: screen.height * 0.5), screen)
            usleep(350_000)
        }
        throw Fail(text: "Couldn't find \"\(label)\" on this page, even after scrolling to the end.")
    }

    /// The switch for a label: the one named that, or the one on the same row as that text.
    private func toggle(_ label: String, _ r: [String: Any]) throws -> Node {
        let n = try bring(label, r.filter { $0.key != "role" })
        if n.isOn != nil && [.switch, .toggle].contains(n.type) { return n }
        let (nodes, _) = try tree()
        let sw = nodes.filter { [.switch, .toggle].contains($0.type) && $0.isOn != nil }
        if let named = Self.find(label, [:], sw) { return named }
        let row = sw.filter { abs($0.frame.midY - n.frame.midY) < 40 }.min { abs($0.frame.midY - n.frame.midY) < abs($1.frame.midY - n.frame.midY) }
        guard let row else { throw Fail(text: "\"\(label)\" has no on/off switch beside it.") }
        return row
    }

    /// Refuses a tap that lands on Share, Post, Send, Delete, Buy and the like unless the user confirmed it.
    private func guardTap(_ p: CGPoint, _ blocked: Set<String>, _ confirmed: Bool) throws {
        guard !confirmed else { return }
        let (nodes, _) = try tree()
        for n in nodes where n.frame.contains(p) {
            for t in [n.label, n.id] where blocked.contains(t.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)) {
                throw Fail(text: "BLOCKED: refused to tap \"\(t)\" without explicit confirmation.")
            }
        }
    }
}
