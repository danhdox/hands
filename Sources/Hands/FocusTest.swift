import AppKit

/// Developer check, run by scripts/focus-test.sh on two scratch windows: types 200 letters as the user while
/// Hands brings the other window in front to type there. Every letter must reach the user's window, in order,
/// and none the other one. Also checks that a borrowed clipboard comes back byte for byte.
@MainActor
enum FocusTest {
    /// Marks the faked typing. Different for each run, so two tests at once can't take each other's keys.
    nonisolated static let mark = Int64(7_413_000_000) + Int64(getpid())

    static func run(user: String, target: String) -> Bool {
        var ok = clipboard()
        func app(_ id: String) -> NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: id).first }
        guard let u = app(user), let t = app(target) else { print("FAIL the two test windows aren't open"); return false }
        UserInput.testMark = mark
        watchPassed()
        let before = NSWorkspace.shared.frontmostApplication
        defer { before?.activate() }
        guard everyWaitEnds(before) else { return false }
        for (round, midBurst) in [false, true].enumerated() {
            Thread.sleep(forTimeInterval: UserInput.needed + 0.3)
            leaveIfUserIsBack(before)
            u.activate()
            for _ in 0..<40 where NSWorkspace.shared.frontmostApplication?.processIdentifier != u.processIdentifier { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == u.processIdentifier else { print("FAIL couldn't bring the user's test window in front"); return false }
            guard UserInput.waitForFocus(u.processIdentifier) else { print("FAIL the user's test window never got the keyboard"); return false }
            let typed = DispatchSemaphore(value: 0), typing = Flag()
            let type = { typing.set(); Thread.detachNewThread { typeAsUser(round); typed.signal() } }
            let ctx = ActionContext(pid: t.processIdentifier, windowID: Windows.front(of: t.processIdentifier)?.id,
                                    shot: Shot(url: URL(fileURLWithPath: "/dev/null"), pixelSize: .zero, bounds: .zero), items: [])
            var sent = 0, message = "wasn't stopped"
            if !midBurst { DispatchQueue.global().asyncAfter(deadline: .now() + 0.05, execute: type) }
            let start = Date()
            do {
                try ActionRunner.withContinuityHID(needsFocus: true, requireFrontmost: true, ctx: ctx) { hid in
                    let began = CFAbsoluteTimeGetCurrent()
                    for i in 0..<60 {
                        if UserInput.realUser(since: testBegan) { return }
                        if i == 5, midBurst { type() }
                        if UserInput.cameBack(since: began) { message = "stopped part-way"; return }
                        key("X", hid, mark: 0); sent += 1
                        usleep(15_000)
                    }
                }
            } catch { message = "stopped before typing" }
            let held = Int(Date().timeIntervalSince(start) * 1000)
            // Later bursts must be refused while the user goes on typing.
            var refused = 0
            for _ in 0..<4 where !UserInput.realUser(since: testBegan) {
                do { try ActionRunner.withContinuityHID(needsFocus: true, requireFrontmost: true, ctx: ctx) { _ in } } catch { refused += 1 }
                usleep(100_000)
            }
            leaveIfUserIsBack(before)
            // If the burst gave up before its body ran, round 2 never began typing: say so instead of waiting for it.
            guard typing.isSet else { print("FAIL round \(round + 1): the other window never came in front (\(message)), so nothing was typed"); saveTrace(); return false }
            guard typed.wait(timeout: .now() + 15) == .success else { print("FAIL round \(round + 1): the typing never finished"); saveTrace(); return false }
            leaveIfUserIsBack(before)
            let pass = message != "wasn't stopped" && refused == 4 && sent < 60
            print("\(pass ? "PASS" : "FAIL") round \(round + 1), user types \(midBurst ? "during" : "just before") the burst: \(message), \(sent) of 60 sent, user's app back after \(held) ms, \(refused) of 4 later bursts refused")
            ok = ok && pass
        }
        print("DELIVERED \(UserInput.testDelivered)")
        saveTrace()
        return ok
    }

    /// When the test began. Any touch by the real user after this ends it.
    nonisolated(unsafe) private static var testBegan = CFAbsoluteTimeGetCurrent()

    /// Nothing here may wait for ever: after 45 seconds the test gives the keyboard back and fails. The real user
    /// coming back ends it sooner still (checked here four times a second, and between steps).
    private static func everyWaitEnds(_ before: NSRunningApplication?) -> Bool {
        setlinebuf(stdout)
        _ = UserInput.idle; usleep(100_000)
        guard UserInput.idle >= UserInput.needed else { print("SKIP the Mac is in use"); exit(3) }
        testBegan = CFAbsoluteTimeGetCurrent()
        let pid = before?.processIdentifier
        Thread.detachNewThread {
            while CFAbsoluteTimeGetCurrent() - testBegan < 45, !UserInput.realUser(since: testBegan) { usleep(250_000) }
            let back = UserInput.realUser(since: testBegan)
            UserInput.dropHeld()
            if let pid { NSRunningApplication(processIdentifier: pid)?.activate() }
            print(back ? "SKIP the user came back; the test stopped at once" : "FAIL the test was still running after 45 seconds")
            saveTrace()
            exit(back ? 3 : 1)
        }
        return true
    }

    private static func leaveIfUserIsBack(_ before: NSRunningApplication?) {
        guard UserInput.realUser(since: testBegan) else { return }
        UserInput.dropHeld(); before?.activate()
        print("SKIP the user came back; the test stopped at once"); saveTrace(); exit(3)
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock(); private var on = false
        func set() { lock.lock(); on = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return on }
    }

    /// Where each faked key went, step by step, written to the file named by HANDS_TEST_TRACE.
    nonisolated private static func saveTrace() {
        guard let path = ProcessInfo.processInfo.environment["HANDS_TEST_TRACE"], !path.isEmpty else { return }
        try? UserInput.testTrace.write(toFile: path, atomically: true, encoding: .utf8)
    }

    /// Watches, without changing anything, which of the faked keys get past Hands on their way to an app.
    private static func watchPassed() {
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        guard let port = CGEvent.tapCreate(tap: .cgAnnotatedSessionEventTap, place: .tailAppendEventTap, options: .listenOnly, eventsOfInterest: mask, callback: { _, _, e, _ in
            UserInput.traceKey("to apps", e)
            return Unmanaged.passUnretained(e)
        }, userInfo: nil) else { return }
        Thread.detachNewThread { CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes); CFRunLoopRun() }
    }

    /// The risky moment of round 1 many times over: the user starts typing just as Hands begins to bring the other
    /// window in front. 16 letters a time; scripts/focus-test.sh (STRESS=n) checks that all of them arrived.
    static func stress(user: String, target: String, times: Int) -> Bool {
        func app(_ id: String) -> NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: id).first }
        guard let u = app(user), let t = app(target) else { print("FAIL the two test windows aren't open"); return false }
        UserInput.testMark = mark
        watchPassed()
        let before = NSWorkspace.shared.frontmostApplication
        defer { before?.activate(); saveTrace() }
        guard everyWaitEnds(before) else { return false }
        var stopped = 0
        for round in 0..<min(times, 15) {
            Thread.sleep(forTimeInterval: UserInput.needed + 0.3)
            leaveIfUserIsBack(before)
            u.activate()
            for _ in 0..<40 where NSWorkspace.shared.frontmostApplication?.processIdentifier != u.processIdentifier { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == u.processIdentifier, UserInput.waitForFocus(u.processIdentifier) else { print("FAIL couldn't bring the user's test window in front"); return false }
            UserInput.trace("round \(round)")
            let typed = DispatchSemaphore(value: 0)
            let ctx = ActionContext(pid: t.processIdentifier, windowID: Windows.front(of: t.processIdentifier)?.id,
                                    shot: Shot(url: URL(fileURLWithPath: "/dev/null"), pixelSize: .zero, bounds: .zero), items: [])
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(35 + (round * 7) % 45)) { Thread.detachNewThread { typeAsUser(round, count: 16); typed.signal() } }
            var sent = 0
            do {
                try ActionRunner.withContinuityHID(needsFocus: true, requireFrontmost: true, ctx: ctx) { hid in
                    let began = CFAbsoluteTimeGetCurrent()
                    for _ in 0..<60 {
                        if UserInput.cameBack(since: began) || UserInput.realUser(since: testBegan) { return }
                        key("X", hid, mark: 0); sent += 1
                        usleep(15_000)
                    }
                }
            } catch {}
            guard typed.wait(timeout: .now() + 5) == .success else { print("FAIL round \(round + 1): the typing never finished"); return false }
            leaveIfUserIsBack(before)
            if sent < 60 { stopped += 1 }
        }
        Thread.sleep(forTimeInterval: 0.3)
        print("\(stopped == min(times, 15) ? "PASS" : "FAIL") \(stopped) of \(min(times, 15)) bursts stopped for the user")
        print("DELIVERED \(UserInput.testDelivered)")
        return stopped == min(times, 15)
    }

    /// The holding part alone, without bringing anything in front: letters typed as the user during a hold must
    /// all arrive in the scratch window, in order, and nowhere else.
    static func hold(user: String) -> Bool {
        guard let u = NSRunningApplication.runningApplications(withBundleIdentifier: user).first else { print("FAIL the test window isn't open"); return false }
        UserInput.testMark = mark
        _ = UserInput.idle; Thread.sleep(forTimeInterval: 0.4)
        guard UserInput.idle >= 3 else { print("SKIP the Mac is in use"); return false }
        let source = CGEventSource(stateID: .hidSystemState)
        UserInput.hold()
        // First a key that does nothing (F20), so a broken gate can't type into the user's app.
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: 90, keyDown: down)
            e?.setIntegerValueField(.eventSourceUserData, value: UserInput.testMark); e?.post(tap: .cghidEventTap)
        }
        usleep(80_000)
        guard UserInput.heldCount == 2 else { UserInput.release(to: u.processIdentifier); print("FAIL keys weren't held (\(UserInput.heldCount) of 2)"); return false }
        for c in "abcdefghijklmnopqrstuvwyzabcdefghijklmnopqrstuvwyz" { key(String(c), source, mark: UserInput.testMark); usleep(3_000) }
        usleep(50_000)
        let n = UserInput.heldCount
        UserInput.release(to: u.processIdentifier)
        print("\(n == 102 ? "PASS" : "FAIL") \(n) of 102 key events held, none let through")
        return n == 102
    }

    /// Where key presses go when a hold starts in the middle of typing. Uses F20, which does nothing, and takes no focus.
    /// Every key-down and key-up must be either let through or held, never lost and never both. One press may
    /// straddle the start: its key-down already past when the hold began, its key-up held and passed on afterwards
    /// (a key takes a few milliseconds to travel, and a real key stays down for far longer). Never the other way round.
    static func gate() -> Bool {
        // Holds back the keyboard for a fifth of a second at a time, so it waits for the user to pause.
        func quiet() -> Double { [CGEventType.mouseMoved, .leftMouseDown, .keyDown, .scrollWheel].map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? 0 }
        for _ in 0..<120 where quiet() < 3 { usleep(500_000) }
        guard quiet() >= 3 else { print("SKIP the Mac is in use"); return false }
        UserInput.testMark = mark
        // Watches the last stop before the apps, so it is after both gates whichever was made first.
        let seen = Seen()
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        guard let port = CGEvent.tapCreate(tap: .cgAnnotatedSessionEventTap, place: .tailAppendEventTap, options: .listenOnly, eventsOfInterest: mask, callback: { _, type, e, info in
            if e.getIntegerValueField(.eventSourceUserData) == FocusTest.mark { UserInput.traceKey("to apps", e); Unmanaged<Seen>.fromOpaque(info!).takeUnretainedValue().add(type == .keyDown) }
            return Unmanaged.passUnretained(e)
        }, userInfo: Unmanaged.passUnretained(seen).toOpaque()) else { return false }
        Thread.detachNewThread { CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes); CFRunLoopRun() }
        usleep(200_000)
        let source = CGEventSource(stateID: .hidSystemState)
        // A hold that is the very first thing asked of UserInput must keep keys back too.
        _ = CGEvent(keyboardEventSource: source, virtualKey: 90, keyDown: true)   // the first one made is slow
        UserInput.trace("cold hold")
        UserInput.hold()
        for _ in 0..<16 {
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: source, virtualKey: 90, keyDown: down)
                e?.setIntegerValueField(.eventSourceUserData, value: mark)
                if let e { UserInput.traceKey("post", e) }
                e?.post(tap: .cghidEventTap)
            }
            usleep(5_000)
        }
        usleep(80_000)
        let first = UserInput.heldTypes.count, (fd, fu) = seen.counts
        UserInput.dropHeld()
        let cold = first == 32 && fd + fu == 0
        print("\(cold ? "PASS" : "FAIL") a hold begun before Hands was listening kept \(first) of 32 key events, \(fd + fu) got through, \(32 - first - fd - fu) lost")
        Thread.sleep(forTimeInterval: 0.4)
        var bad = 0
        for trial in 0..<20 {
            seen.reset(); UserInput.trace("trial \(trial)")
            let done = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                for _ in 0..<8 {
                    for down in [true, false] {
                        let e = CGEvent(keyboardEventSource: source, virtualKey: 90, keyDown: down)
                        e?.setIntegerValueField(.eventSourceUserData, value: mark)
                        if let e { UserInput.traceKey("post", e) }
                        e?.post(tap: .cghidEventTap)
                    }
                    usleep(20_000)
                }
                done.signal()
            }
            usleep(useconds_t(40_000 + trial * 1_000))
            let t = CFAbsoluteTimeGetCurrent()
            UserInput.hold()
            let ms = (CFAbsoluteTimeGetCurrent() - t) * 1000
            _ = done.wait(timeout: .now() + 5); usleep(60_000)
            let held = UserInput.heldTypes
            UserInput.dropHeld()
            let (d, u) = seen.counts
            let hd = held.filter { $0 }.count, hu = held.count - hd
            if d + hd != 8 || u + hu != 8 || u > d || d - u > 1 { bad += 1; print("  trial \(trial): through \(d) down \(u) up, held \(hd) down \(hu) up, of 8 each (hold took \(String(format: "%.1f", ms)) ms)") }
        }
        saveTrace()
        print("\(bad == 0 ? "PASS" : "FAIL") \(20 - bad) of 20 holds started mid-typing without losing a key, doubling one, or letting a key-up past whose key-down was held")
        return bad == 0 && cold
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock(); private var d = 0, u = 0
        func add(_ down: Bool) { lock.lock(); if down { d += 1 } else { u += 1 }; lock.unlock() }
        func reset() { lock.lock(); d = 0; u = 0; lock.unlock() }
        var counts: (Int, Int) { lock.lock(); defer { lock.unlock() }; return (d, u) }
    }

    nonisolated private static func key(_ s: String, _ source: CGEventSource?, mark: Int64) {
        let u = Array(s.utf16)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
            e.flags = []
            e.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
            if mark != 0 { e.setIntegerValueField(.eventSourceUserData, value: mark) }
            UserInput.traceKey("post", e)
            e.post(tap: .cghidEventTap)
        }
    }

    /// 200 characters at about 33 a second, faster than anyone types.
    nonisolated private static func typeAsUser(_ round: Int, count: Int = 200) {
        let letters = Array("abcdefghijklmnopqrstuvwyz")
        let source = CGEventSource(stateID: .hidSystemState)
        // Stops the moment the real user is back, so no faked letter can land in what they are doing.
        for i in 0..<count where !UserInput.realUser(since: testBegan) { key(String(letters[(i + round) % letters.count]), source, mark: UserInput.testMark); usleep(30_000) }
    }

    private static func clipboard() -> Bool {
        let board = NSPasteboard(name: NSPasteboard.Name("hands-focus-test"))
        defer { board.releaseGlobally() }
        func contents() -> [[String: Data]] {
            (board.pasteboardItems ?? []).map { i in Dictionary(uniqueKeysWithValues: i.types.compactMap { t in i.data(forType: t).map { (t.rawValue, $0) } }) }
        }
        let a = NSPasteboardItem(), b = NSPasteboardItem()
        a.setString("héllo 👋", forType: .string); a.setData(Data("{\\rtf1 hi}".utf8), forType: .rtf)
        b.setData(Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }), forType: .png); b.setString("file:///tmp/a.txt", forType: .fileURL)
        board.clearContents(); board.writeObjects([a, b])
        let before = contents()
        let lent = BorrowedClipboard(board)
        lent.lend("caption 1"); lent.lend("caption 2")
        let during = board.string(forType: .string) == "caption 2"
        lent.giveBack()
        let same = contents() == before && before.count == 2
        let second = BorrowedClipboard(board)
        second.lend("caption"); board.clearContents(); board.setString("user's copy", forType: .string); second.giveBack()
        let kept = board.string(forType: .string) == "user's copy"
        print("\(during && same ? "PASS" : "FAIL") clipboard comes back byte for byte (2 items, 4 formats)")
        print("\(kept ? "PASS" : "FAIL") something the user copied meanwhile is kept")
        return during && same && kept
    }
}
