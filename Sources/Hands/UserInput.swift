import AppKit

/// Knows when the *user* last touched the mouse or keyboard, as opposed to events Hands or a script posted.
/// iPhone Mirroring and file panels only take real pointer events, so Hands borrows the pointer there; it
/// waits until the user is away, and lets go the moment they come back.
enum UserInput {
    /// Seconds without a touch before Hands may borrow the pointer. `defaults write <bundle id> pointerIdleSeconds 30` changes it.
    static var needed: Double {
        let v = UserDefaults.standard.double(forKey: "pointerIdleSeconds")
        return v > 0 ? v : 60
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var last: CFAbsoluteTime = 0
    nonisolated(unsafe) private static var watching = false
    nonisolated(unsafe) private static var tap: CFMachPort?

    /// Starts listening (never blocking or changing events) on its own thread, so it sees the user even
    /// while the main thread is in the middle of a swipe.
    static func start() {
        lock.lock(); defer { lock.unlock() }
        guard tap == nil else { return }
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged, .keyDown, .flagsChanged, .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask, callback: { _, type, e, _ in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { UserInput.rearm() }
            // Hardware events come from the kernel (pid 0); posted ones carry the poster's pid.
            else if e.getIntegerValueField(.eventSourceUnixProcessID) == 0 { UserInput.touched() }
            return Unmanaged.passUnretained(e)
        }, userInfo: nil) else { return }
        tap = port
        // Until the tap has seen something, trust the system's own idle clock.
        last = CFAbsoluteTimeGetCurrent() - systemIdle()
        watching = true
        let t = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            CFRunLoopRun()
        }
        t.name = "Hands user input"
        t.start()
    }

    private static func touched() { lock.lock(); last = CFAbsoluteTimeGetCurrent(); lock.unlock() }
    private static func rearm() { if let tap { CGEvent.tapEnable(tap: tap, enable: true) } }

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

    static let busyMessage = "The user is using their Mac, and this window only takes the real mouse and keyboard, so I didn't touch it. Wait until they've been away for a minute, or for an iPhone use hands_phone, which never needs their pointer."

    /// Waits a while for the user to step away, then gives up with a clear message.
    static func waitUntilAway(upTo seconds: Double = 45) async throws {
        let end = Date().addingTimeInterval(seconds)
        while idle < needed {
            // No point waiting if they can't have been away long enough by then.
            guard needed - idle <= end.timeIntervalSinceNow else { throw HandsError.message(busyMessage) }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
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
