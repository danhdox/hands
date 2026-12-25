import AppKit

/// Knows when the *user* last touched the mouse or keyboard, as opposed to events Hands or a script posted.
/// iPhone Mirroring and file panels only take real pointer events, so Hands borrows the pointer there; it
/// waits for a pause in what the user is doing, and lets go the moment they touch anything.
enum UserInput {
    /// Seconds without a touch before Hands may borrow the pointer. `defaults write <bundle id> pointerIdleSeconds 60` changes it.
    static var needed: Double {
        let v = UserDefaults.standard.double(forKey: "pointerIdleSeconds")
        return v > 0 ? v : 3
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var last: CFAbsoluteTime = 0
    nonisolated(unsafe) private static var watching = false
    nonisolated(unsafe) private static var tap: CFMachPort?

    /// Starts listening (never blocking or changing events) on its own thread, so it sees the user even
    /// while the main thread is in the middle of a swipe. The gates exist, switched off, and are being served
    /// by the time this returns: a hold that follows at once must find them, or the first keys get past it.
    static func start() {
        lock.lock(); defer { lock.unlock() }
        guard tap == nil else { return }
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged, .keyDown, .flagsChanged, .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask, callback: { _, type, e, _ in
            UserInput.testSaw(e)
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { UserInput.rearm() }
            // Hardware events come from the kernel (pid 0); posted ones carry the poster's pid.
            else if UserInput.isUser(e), !UserInput.isStill(type, e) { UserInput.touched(real: e.getIntegerValueField(.eventSourceUnixProcessID) == 0) }
            return Unmanaged.passUnretained(e)
        }, userInfo: nil) else { return }
        tap = port
        // Until the tap has seen something, trust the system's own idle clock.
        last = CFAbsoluteTimeGetCurrent() - systemIdle()
        watching = true
        // Two gates: while macOS switches apps, a key can slip past the first and arrive late in the new app.
        gates = [CGEventTapLocation.cghidEventTap, .cgSessionEventTap].compactMap(makeGate)
        let ports = [port] + gates
        let ready = DispatchSemaphore(value: 0)
        let t = Thread {
            for p in ports { CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, p, 0), .commonModes) }
            CGEvent.tapEnable(tap: port, enable: true)
            ready.signal()
            CFRunLoopRun()
        }
        t.name = "Hands user input"
        t.start()
        _ = ready.wait(timeout: .now() + 1)
    }

    private static func touched(real: Bool = true) { lock.lock(); last = CFAbsoluteTimeGetCurrent(); if real { lastReal = last }; lock.unlock() }
    /// The focus test fakes a user; this is the real one, so the test can get out of their way.
    nonisolated(unsafe) private static var lastReal: CFAbsoluteTime = 0
    static func realUser(since t: CFAbsoluteTime) -> Bool { lock.lock(); defer { lock.unlock() }; return lastReal > t }
    private static func rearm() { if let tap { CGEvent.tapEnable(tap: tap, enable: true) } }

    /// `--focus-test` marks the typing it fakes, so it counts as the user's.
    nonisolated(unsafe) static var testMark: Int64 = 0
    private static func isUser(_ e: CGEvent) -> Bool {
        e.getIntegerValueField(.eventSourceUnixProcessID) == 0 || (testMark != 0 && e.getIntegerValueField(.eventSourceUserData) == testMark)
    }

    /// A move that goes nowhere (a mouse resting on the desk sends these) isn't the user.
    private static func isStill(_ type: CGEventType, _ e: CGEvent) -> Bool {
        type == .mouseMoved && e.getIntegerValueField(.mouseEventDeltaX) == 0 && e.getIntegerValueField(.mouseEventDeltaY) == 0
    }

    // MARK: Holding what the user types while another app is briefly in front

    nonisolated(unsafe) private static var gates: [CFMachPort] = []
    nonisolated(unsafe) private static var holding = false
    nonisolated(unsafe) private static var holdBegan: CFAbsoluteTime = 0
    nonisolated(unsafe) private static var held: [CGEvent] = []   // in memory only, never logged

    /// A tap that can keep events back. It is switched on only for the length of a burst. Called with the lock held.
    private static func makeGate(_ place: CGEventTapLocation) -> CFMachPort? {
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let port = CGEvent.tapCreate(tap: place, place: .tailAppendEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, e, info in
            let gate = Int(bitPattern: info)
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { UserInput.trace("gate\(gate) notice \(type.rawValue)"); UserInput.rearmGate(); return nil }
            return UserInput.keepBack(type, e, gate) ? nil : Unmanaged.passUnretained(e)
        }, userInfo: UnsafeMutableRawPointer(bitPattern: Int(place.rawValue) + 1))
        if let port { CGEvent.tapEnable(tap: port, enable: false) }
        return port
    }

    private static func rearmGate() {
        lock.lock(); defer { lock.unlock() }
        // Switching a gate off leaves a "disabled" notice that turns up at the next hold. Restarting a gate that is
        // already running drops the key passing through it, so only restart one that is really off.
        if holding { for g in gates where !CGEvent.tapIsEnabled(tap: g) { trace("gate re-enabled"); CGEvent.tapEnable(tap: g, enable: true) } }
    }

    private static func keepBack(_ type: CGEventType, _ e: CGEvent, _ gate: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        // Never keep the keyboard for long, whatever has gone wrong.
        guard holding, CFAbsoluteTimeGetCurrent() - holdBegan < 6, isUser(e) else { traceKey(gate == 1 ? "gate-hid pass" : "gate-session pass", e); return false }
        traceKey(gate == 1 ? "gate-hid held" : "gate-session held", e)
        // A click is dropped: the pointer was moved, so it isn't where the user meant to click.
        if [.keyDown, .keyUp, .flagsChanged].contains(type), let copy = e.copy() { held.append(copy) }
        return true
    }

    static var heldCount: Int { lock.lock(); defer { lock.unlock() }; return held.count }

    /// For the gate test: which held events are key-downs, and a way to let them go without sending them.
    /// Only the test's own marked keys are counted and dropped. Anything the real user typed meanwhile is passed on.
    private static func isTest(_ e: CGEvent) -> Bool { testMark != 0 && e.getIntegerValueField(.eventSourceUserData) == testMark }
    static var heldTypes: [Bool] { lock.lock(); defer { lock.unlock() }; return held.filter(isTest).map { $0.type == .keyDown } }
    static func dropHeld() {
        lock.lock()
        let theirs = held.filter { !isTest($0) }.sorted { $0.timestamp < $1.timestamp }
        held = []; holding = false
        gates.forEach { CGEvent.tapEnable(tap: $0, enable: false) }
        lock.unlock()
        for e in theirs { e.post(tap: .cgSessionEventTap) }
    }

    static func hold() {
        start()
        lock.lock(); defer { lock.unlock() }
        holding = true; holdBegan = CFAbsoluteTimeGetCurrent()
        trace("hold")
        gates.forEach { CGEvent.tapEnable(tap: $0, enable: true) }
        trace("hold on")
    }

    // MARK: Trace for the focus test: only its own marked typing and Hands' own steps, never the user's keys

    private static let traceLock = NSLock()
    nonisolated(unsafe) private static var traced: [(at: CFAbsoluteTime, what: String, key: UniChar, down: Bool, id: UInt64)] = []
    static func trace(_ what: @autoclosure () -> String, key: UniChar = 0, down: Bool = false, id: UInt64 = 0) {
        guard testMark != 0 else { return }
        let t = CFAbsoluteTimeGetCurrent(), w = what()
        traceLock.lock(); traced.append((t, w, key, down, id)); traceLock.unlock()
    }
    static func traceKey(_ what: String, _ e: CGEvent) {
        guard testMark != 0, e.getIntegerValueField(.eventSourceUserData) == testMark else { return }
        var n = 0; var c: UniChar = 0
        e.keyboardGetUnicodeString(maxStringLength: 1, actualStringLength: &n, unicodeString: &c)
        trace(what, key: n > 0 && c > 32 ? c : 0x2423, down: e.type == .keyDown, id: e.timestamp / 1000 % 100_000_000)
    }
    static var testTrace: String {
        traceLock.lock(); defer { traceLock.unlock() }
        guard let zero = traced.first?.at else { return "" }
        var text = ""
        for e in traced {
            text += String(format: "%9.1f ", (e.at - zero) * 1000) + e.what
            if e.key != 0 {
                text += " " + String(utf16CodeUnits: [e.key], count: 1)
                text += e.down ? "↓" : "↑"
                text += " #\(e.id)"
            }
            text += "\n"
        }
        return text
    }

    /// Letters of the focus test's faked typing that macOS delivered at all, in the order Hands first saw them.
    nonisolated(unsafe) private static var saw = ""
    private static func testSaw(_ e: CGEvent) {
        traceKey("hid-head", e)
        guard testMark != 0, e.type == .keyDown, e.getIntegerValueField(.eventSourceUserData) == testMark else { return }
        let c = describe(e).dropLast()
        lock.lock(); saw += c; lock.unlock()
    }
    static var testDelivered: String { lock.lock(); defer { lock.unlock() }; return saw }

    /// Only for the faked typing of the focus test; the user's own keys are never logged.
    private static func describe(_ e: CGEvent) -> String {
        guard e.getIntegerValueField(.eventSourceUserData) == testMark else { return "?" }
        var n = 0; var c = [UniChar](repeating: 0, count: 4)
        e.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &n, unicodeString: &c)
        return String(utf16CodeUnits: c, count: n) + (e.type == .keyDown ? "↓" : "↑")
    }

    /// Waits (up to 1.5 seconds) until an app really has the keyboard. NSWorkspace calls it frontmost a moment
    /// earlier, and a key sent in between still goes to the app before it.
    @discardableResult static func waitForFocus(_ pid: pid_t) -> Bool {
        let system = AXUIElementCreateSystemWide()
        for _ in 0..<60 {
            var app: AnyObject?
            var focused: pid_t = 0
            if AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &app) == .success, let app {
                AXUIElementGetPid(app as! AXUIElement, &focused)
                if focused == pid { trace("keyboard is with \(pid)"); usleep(80_000); return true }
            }
            usleep(25_000)
        }
        return false
    }

    /// Passes on what was held, in order, to the user's app, and stops holding. Keys pressed while this runs join the queue.
    static func release(to pid: pid_t?) {
        var n = 0
        while true {
            lock.lock()
            let batch = held.sorted { $0.timestamp < $1.timestamp }
            held = []
            if batch.isEmpty {
                holding = false
                trace("release end")
                gates.forEach { CGEvent.tapEnable(tap: $0, enable: false) }
                trace("gates off")
                lock.unlock()
                break
            }
            lock.unlock()
            if testMark != 0 { NSLog("Hands: test keys %@", batch.prefix(8).map(describe).joined(separator: " ")) }
            for e in batch {
                traceKey("pass on", e)
                e.setIntegerValueField(.eventSourceUserData, value: 0)
                if let pid { e.postToPid(pid) } else { e.post(tap: .cgSessionEventTap) }
                usleep(2_000)
            }
            n += batch.count
        }
        if n > 0 { NSLog("Hands: passed on %d key events the user typed meanwhile", n) }
    }

    private static func systemIdle() -> Double {
        [CGEventType.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]
            .map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? 0
    }

    static var idle: Double {
        start()
        lock.lock(); defer { lock.unlock() }
        return watching ? CFAbsoluteTimeGetCurrent() - last : systemIdle()
    }

    static func cameBack(since t: CFAbsoluteTime) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return watching && last > t
    }

    nonisolated(unsafe) private static var bursts = 0
    nonisolated(unsafe) private static var aborts = 0

    /// One line per borrow of the pointer: how long it was held, and how often the user cut one short.
    static func logBurst(since t: CFAbsoluteTime) {
        let back = cameBack(since: t)
        lock.lock(); bursts += 1; if back { aborts += 1 }; let (b, a) = (bursts, aborts); lock.unlock()
        NSLog("Hands: held the pointer %.0f ms%@ (%d so far, %d cut short)", (CFAbsoluteTimeGetCurrent() - t) * 1000, back ? ", user came back" : "", b, a)
    }

    /// Developer check (`Hands --self-test`): Hands' own events mustn't look like the user, and a swipe must
    /// travel its full distance and close its gesture. The cursor moves by one point and back.
    static func selfTest() -> Bool {
        var ok = true
        func check(_ name: String, _ pass: Bool, _ detail: String = "") { print("\(pass ? "PASS" : "FAIL") \(name) \(detail)"); ok = ok && pass }
        start(); usleep(300_000)
        check("listening for the user", watching)
        guard let at = CGEvent(source: nil)?.location else { return false }
        let t = CFAbsoluteTimeGetCurrent()
        CGWarpMouseCursorPosition(CGPoint(x: at.x + 1, y: at.y)); usleep(60_000)
        CGWarpMouseCursorPosition(at); usleep(60_000)
        let own = CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: .mouseMoved, mouseCursorPosition: at, mouseButton: .left)
        own?.post(tap: .cghidEventTap); usleep(150_000)
        check("own warp and move aren't the user", !cameBack(since: t), "(fails if you touched the mouse just now)")
        for (dy, dx) in [(400.0, 0.0), (-7, 0), (0, 333), (1400, 0)] {
            var y = 0.0, x = 0.0, scroll: [Int64] = [], glide: [Int64] = []
            let start = CFAbsoluteTimeGetCurrent()
            _ = MirrorSwipe.post(dy: dy, dx: dx, at: at, source: nil) { e in
                let s = e.getIntegerValueField(.scrollWheelEventScrollPhase), m = e.getIntegerValueField(.scrollWheelEventMomentumPhase)
                if s != 0 { scroll.append(s); y -= e.getDoubleValueField(.scrollWheelEventPointDeltaAxis1); x -= e.getDoubleValueField(.scrollWheelEventPointDeltaAxis2) }
                if m != 0 { glide.append(m) }
            }
            let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
            check("swipe \(Int(dy)),\(Int(dx))", y == dy && x == dx && scroll.first == 1 && scroll.last == 4 && glide == [1, 2, 3], "travelled \(y),\(x) in \(ms) ms")
        }
        let u = CFAbsoluteTimeGetCurrent()
        var sent = 0, after = 0
        let done = MirrorSwipe.post(dy: 400, dx: 0, at: at, source: nil) { _ in sent += 1; if sent == 5 { touched() } else if sent > 5 { after += 1 } }
        check("swipe stops when the user is back", !done && after == 4, "\(after) closing events after the touch")
        check("the user's return is noticed", cameBack(since: u) && idle < 5)
        return ok
    }

    static let busyMessage = "The user is using their Mac, and this window only takes the real mouse and keyboard, so I didn't touch it. I waited for a short pause and there wasn't one. Just try the same step again; the user doesn't have to do anything."

    /// How long without a touch before Hands may switch desktops to reach a window: the user has left the Mac.
    static let awaySeconds: Double = 120
    static let otherDesktopMessage = "This window is on another desktop, and using it would slide the user's screen over there, so I didn't touch it. Don't keep retrying. Use hands_phone if the user has agreed to it, or tell them this can go on once they drag the window to the desktop they're on, or when they've been away from the Mac for 2 minutes."

    /// Waits for the user to pause (a few seconds without a touch), then gives up with a clear message.
    static func waitUntilAway(upTo seconds: Double = 45) async throws {
        // A hidden test copy runs while the user works: it must never take their pointer or keyboard.
        if Config.noOverlay { throw HandsError.message("This needs the real pointer or keyboard, which a hidden test copy never takes.") }
        let end = Date().addingTimeInterval(seconds)
        while idle < needed {
            // No point waiting if they can't have been away long enough by then.
            guard needed - idle <= end.timeIntervalSinceNow else { throw HandsError.message(busyMessage) }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    }
}

/// Lends the clipboard to a paste and gives back everything that was on it: every item and every format,
/// not only plain text. If the user copied something meanwhile, theirs stays.
final class BorrowedClipboard {
    private let board: NSPasteboard
    private let items: [[(NSPasteboard.PasteboardType, Data)]]
    private var mine: Int?

    init(_ board: NSPasteboard = .general) {
        self.board = board
        items = (board.pasteboardItems ?? []).map { item in item.types.compactMap { t in item.data(forType: t).map { (t, $0) } } }
    }

    func lend(_ text: String) {
        board.clearContents()
        board.setString(text, forType: .string)
        mine = board.changeCount
    }

    func giveBack() {
        guard let mine, board.changeCount == mine else { return }
        self.mine = nil
        board.clearContents()
        board.writeObjects(items.map { formats in
            let item = NSPasteboardItem()
            for (type, data) in formats { item.setData(data, forType: type) }
            return item
        })
    }
}

/// A trackpad-style swipe for iPhone Mirroring: pixel deltas with a start, a finish and an ended glide.
/// Plain wheel clicks never tell iOS the gesture ended, which can leave a page locked.
enum MirrorSwipe {
    /// Positive `dy` shows what is further down, positive `dx` what is further right.
    /// Returns false if the user came back part-way; the gesture is always closed properly.
    static func post(dy: Double, dx: Double, at p: CGPoint, source: CGEventSource?, emit: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }) -> Bool {
        let began = CFAbsoluteTimeGetCurrent()
        func send(_ y: Double, _ x: Double, _ field: CGEventField, _ phase: Int64) {
            guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(-y), wheel2: Int32(-x), wheel3: 0) else { return }
            e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            e.setIntegerValueField(field, value: phase)
            e.location = p
            emit(e)
            usleep(16_000)
        }
        let n = 25
        var sentY = 0.0, sentX = 0.0, finished = true
        for i in 1...n {
            // Share the remainder out, so short swipes travel the full distance too.
            let y = (dy * Double(i) / Double(n)).rounded() - sentY, x = (dx * Double(i) / Double(n)).rounded() - sentX
            sentY += y; sentX += x
            send(y, x, .scrollWheelEventScrollPhase, i == 1 ? 1 : 2)
            if UserInput.cameBack(since: began) { finished = false; break }
        }
        if finished { usleep(150_000) }
        send(0, 0, .scrollWheelEventScrollPhase, 4)
        send(dy == 0 ? 0 : 1, dx == 0 ? 0 : 1, .scrollWheelEventMomentumPhase, 1)
        send(dy == 0 ? 0 : 1, dx == 0 ? 0 : 1, .scrollWheelEventMomentumPhase, 2)
        send(0, 0, .scrollWheelEventMomentumPhase, 3)
        return finished
    }
}
