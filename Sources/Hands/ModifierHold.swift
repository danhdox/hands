import AppKit

/// Push-to-talk on a modifier chord with no other key (default: hold ⌘⌥).
/// Fires `onStart` once the chord has been held for `delay` with nothing else pressed,
/// and `onEnd` when it is released. Pressing any other key while holding (⌘⌥Esc, ⌘⌥D…)
/// cancels it, so normal shortcuts keep working.
/// Watching modifier keys in other apps needs Accessibility permission.
@MainActor
final class ModifierHold {
    var onStart: () -> Void = {}
    var onEnd: () -> Void = {}
    /// The chord pressed and let go quickly, with nothing else pressed.
    var onTap: () -> Void = {}

    private let chord: NSEvent.ModifierFlags
    private let delay: TimeInterval
    private var monitors: [Any] = []
    private var pending: DispatchWorkItem?
    private var started = false
    private var blocked = false   // another key was pressed; wait for the chord to be let go

    private static let watched: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]

    init(chord: NSEvent.ModifierFlags = [.command, .option], delay: TimeInterval = 0.45) {
        self.chord = chord
        self.delay = delay
        let handler: (NSEvent) -> Void = { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e) }
        }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel], handler: handler) {
            monitors.append(g)
        }
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel], handler: { e in
            handler(e)
            return e
        }) {
            monitors.append(l)
        }
    }

    private func handle(_ e: NSEvent) {
        if e.type != .flagsChanged && e.type != .keyDown {
            // Clicking or scrolling with ⌘⌥ held is a shortcut, not a request to talk.
            if !started, NSEvent.modifierFlags.intersection(ModifierHold.watched) == chord {
                pending?.cancel()
                pending = nil
                blocked = true
            }
            return
        }
        if e.type == .keyDown {
            // Only a key pressed while the chord is held (⌘⌥Esc, ⌘⌥D…) blocks it.
            // Ordinary typing with no chord down must not.
            let held = e.modifierFlags.intersection(ModifierHold.watched)
            if held == chord, !started {
                pending?.cancel()
                pending = nil
                blocked = true
            }
            return
        }
        let flags = e.modifierFlags.intersection(ModifierHold.watched)
        if flags == chord {
            guard !blocked, !started, pending == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pending = nil
                self.started = true
                self.onStart()
            }
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            if pending != nil, !blocked { onTap() }
            pending?.cancel()
            pending = nil
            if flags.isEmpty { blocked = false }
            if started {
                started = false
                onEnd()
            }
        }
    }
}
