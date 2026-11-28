// InputTap.swift — M0 skeleton of the InputPort (DESIGN §3).
//
// A CGEvent tap that, for M0, is LISTEN-ONLY and logs nothing about ordinary
// typing: the only key material it ever records is the single test chord
// (Ctrl+Opt+Cmd+T). Its real M0 job is proving the tap's *lifecycle*: creation
// under a fresh Accessibility grant, self-re-enable on timeout/user-input
// disable, and re-arm across sleep/wake/unlock — the H2 requirement PLATFORM §7
// calls hard. The swallowing, chord-table dispatch, and modal states arrive
// with later milestones; the seams for them are already here.

import AppKit
import CoreGraphics

final class InputTap {
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    /// The tap's own thread and runloop. The tap must never share the main runloop:
    /// every keystroke in the session waits for this callback, so anything that
    /// blocks main — an AX call into an app that is launching, quitting or showing
    /// a modal dialog — froze the keyboard until macOS disabled the tap for timing
    /// out. Measured 2026-10-21 with main blocked for 3 s: a key waited
    /// 2.8 s with the tap on main, 20 ms with it on its own thread. The log had the
    /// timeouts beside exactly those stalls.
    /// `capsHeld` is only touched on this thread.
    private var tapThread: Thread?
    private var tapLoop: CFRunLoop?

    /// M2: matched chords dispatch commands (and are swallowed). Unmatched
    /// events always pass through untouched.
    var onCommand: (WMCommand) -> Void = { _ in }

    // $mod = CAPS LOCK, held. hidutil remaps Caps -> F18 (applied at startup,
    // no Karabiner); the tap treats a held F18 as the WM modifier — one physical
    // key, exactly the old Hyper feel. Ctrl+Opt+Cmd chords stay as a fallback.
    // Still a chord->command TABLE; the final $mod discussion changes data only.
    private static let capsKeycode: Int64 = 79   // F18
    private var capsHeld = false
    private static let mod: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
    private static let modShift: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand, .maskShift]

    // SPEC §5's binding set, two-column form. $mod = Caps (held).
    // Close is deliberately absent: Cmd+W already closes windows natively.
    private static let digits: [Int64: Int] = [
        18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9, 29: 10,
    ]
    private static let modBindings: [Int64: WMCommand] = [
        123: .focus(.west), 124: .focus(.east),      // ← →  focus column
        125: .focus(.south), 126: .focus(.north),    // ↓ ↑  (cycle tabs)
        48: .cycleTab(true),                         // Tab
        36: .launch("terminal"),                     // Return -> Ghostty
        34: .launch("editor"),                       // i -> VS Code
        31: .launch("browser"),                      // o -> Chrome
        3:  .fullscreen,                             // f
        49: .balance,                                // space
        24: .grow,                                   // =
        27: .shrink,                                 // -
        17: .dump,                                   // t
    ]
    private static let modShiftBindings: [Int64: WMCommand] = [
        123: .move(.west), 124: .move(.east),        // walk window through stacks
        125: .move(.south), 126: .move(.north),      // reorder within stack
        48: .cycleTab(false),                        // Shift+Tab
        49: .floatToggle,                            // Shift+space
        6:  .launch("finder"),                       // Shift+z
    ]

    func start() -> Bool {
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            let me = Unmanaged<InputTap>.fromOpaque(refcon!).takeUnretainedValue()
            switch type {
            case .tapDisabledByTimeout, .tapDisabledByUserInput:
                // macOS disabled us (slow callback or user toggle) — re-enable and log.
                me.enable(reason: "disabled by \(type == .tapDisabledByTimeout ? "timeout" : "user input")")
            case .keyDown, .keyUp:
                let code = event.getIntegerValueField(.keyboardEventKeycode)
                if code == InputTap.capsKeycode {
                    me.capsHeld = (type == .keyDown)
                    return nil   // the mod key itself never reaches apps
                }
                guard type == .keyDown else { break }
                let flags = event.flags.intersection([.maskControl, .maskAlternate, .maskCommand, .maskShift])
                var cmd: WMCommand?
                let shifted = flags == .maskShift
                if me.capsHeld && (flags.isEmpty || shifted) {
                    // Caps+digit is deliberately unbound: macOS already switches
                    // spaces with Ctrl+arrows, and letting the OS do it avoids the
                    // Dock desync that follows a programmatic switch. Caps+Shift+digit
                    // (send window to space N) was dropped 2026-09-14: the private
                    // CGSMoveWindowsToManagedSpace path left the layout and the window
                    // server disagreeing. It is swallowed, not passed through, so the
                    // app under the cursor does not receive a stray Shift+digit.
                    if InputTap.digits[code] != nil {
                        if shifted { return nil }      // unbound: swallow, do nothing
                        cmd = nil                      // pass Caps+digit through
                    } else {
                        cmd = shifted ? InputTap.modShiftBindings[code] : InputTap.modBindings[code]
                    }
                } else if flags == InputTap.mod { cmd = InputTap.modBindings[code] }
                else if flags == InputTap.modShift { cmd = InputTap.modShiftBindings[code] }
                if let cmd {
                    // Hand off, don't work here. A CGEvent tap callback must
                    // return fast: doing the AX writes inline made macOS decide
                    // the tap was unresponsive and DISABLE it ("disabled by
                    // timeout" in the log), so bindings silently died until the
                    // next re-enable. The command runs serially on main; if main
                    // is stalled it waits there, and typing does not.
                    DispatchQueue.main.async { me.onCommand(cmd) }
                    return nil   // swallow: apps never see our chords
                }
            default:
                break
            }
            return Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,   // M2: active — matched chords are swallowed
            eventsOfInterest: CGEventMask(mask),
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.runLoopSource = source
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            self?.tapLoop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "tiling-wm.input"
        thread.qualityOfService = .userInteractive
        thread.start()
        tapThread = thread
        ready.wait()
        CGEvent.tapEnable(tap: tap, enable: true)
        Log.info("input: event tap created and enabled on its own thread (active, mod=Caps)")

        armWakeReArm()
        return true
    }

    /// Runs on the tap thread only (it resets `capsHeld`).
    private func enable(reason: String) {
        guard let tap else { return }
        capsHeld = false   // never wake up with a stuck modifier
        CGEvent.tapEnable(tap: tap, enable: true)
        Log.info("input: tap re-enabled (\(reason))")
    }

    /// Re-enable from another thread: hop onto the tap's runloop first.
    private func enableOnTapThread(reason: String) {
        guard let loop = tapLoop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { [weak self] in
            self?.enable(reason: reason)
        }
        CFRunLoopWakeUp(loop)
    }

    // H2 (PLATFORM §7): macOS invalidates event taps across sleep/lock and never
    // tells you. Re-arm on every wake/unlock — idempotent, event-driven, no polling.
    // The notifications arrive on main; the re-arm itself runs on the tap thread.
    private func armWakeReArm() {
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                self?.enableOnTapThread(reason: "wake (\(note.name.rawValue))")
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in
            self?.enableOnTapThread(reason: "screen unlocked")
        }
    }
}
