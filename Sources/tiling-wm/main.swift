// main.swift — tiling-wm M1: see the world.
//
// M0 proved the permission + tap lifecycle story. M1 adds the sensors layer
// and the observed-world model: AXObserver per app, NSWorkspace lifecycle,
// space-change events — and a debug dump of everything the WM believes,
// triggered by the test chord (Ctrl+Opt+Cmd+T). Still zero window mutation;
// the pure layout core + realization arrive at M2 (DESIGN §5).

import AppKit

// A REAL app lifecycle, not a bare runloop: M1 found that
// activeSpaceDidChangeNotification is not delivered to a plain
// RunLoop.main.run() process even with NSApplication.shared initialized —
// NSWorkspace space events require the NSApp event loop. Accessory policy:
// no Dock icon, no menu bar, but full AppKit notification delivery.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

Log.info("---- tiling-wm M1 starting (pid \(ProcessInfo.processInfo.processIdentifier)) ----")

/// The path the kernel holds for this executable, symlinks resolved. TCC keys a bare
/// executable's Accessibility grant to this path, not to the one launchd was given:
/// launched through a symlinked ~/.local/bin, argv[0] keeps the link and this does not
/// (measured 2026-10-21). When ~/.local/bin was a symlink into a dotfiles checkout, the
/// grant belonged to the link's target; changing the link moved the binary and dropped
/// the grant.
let resolvedPath: String = {
    var buf = [CChar](repeating: 0, count: 4096)
    guard proc_pidpath(getpid(), &buf, UInt32(buf.count)) > 0 else { return "?" }
    return String(cString: buf)
}()
let launchedPath = CommandLine.arguments[0]
Log.info("binary: \(resolvedPath)\(launchedPath == resolvedPath ? "" : " (launched as \(launchedPath))")")

// Bound every AX call this process makes. Set on the system-wide element, the
// timeout applies to all elements. The default measured 1.5 s per call against a
// stopped app (2026-10-21), and attaching to one app makes several
// calls, so an app that is launching, quitting or modal stalled the main thread for
// seconds at a time (6.5 s before one "could not observe" in the log). With this,
// such a call gives up after 0.5 s; a responsive app answers in about 20 ms. A call
// that gives up lands on the paths that already handle a slow app: attach and
// admission retry, and activation re-attaches.
AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)

let world = World()
let sensors = Sensors(world: world)
let manager = Manager(world: world, sensors: sensors)
let inputTap = InputTap()

inputTap.onCommand = { manager.handle($0) }

// SIGUSR1 -> world/tree dump: lets automated self-tests inspect state without
// synthesizing keyboard input (kill -USR1 <pid>).
let usr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
signal(SIGUSR1, SIG_IGN)
usr1.setEventHandler { manager.handle(.dump) }
usr1.resume()

func startUp() {
    // $mod: Caps Lock -> F18 (hidutil, session-scoped -> reapply every start).
    let remap = Process()
    remap.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
    remap.arguments = ["property", "--set",
        #"{"UserKeyMapping":[{"HIDKeyboardModifierMappingSrc":0x700000039,"HIDKeyboardModifierMappingDst":0x70000006D}]}"#]
    remap.standardOutput = FileHandle.nullDevice
    try? remap.run()
    sensors.start()
    manager.start()
    if inputTap.start() {
        Log.info("v0.3 up: two-column tiling. mod=CAPS (held; Ctrl+Opt+Cmd fallback): ←→ column focus · ↑↓ cycle tabs · +Shift send/reorder · space balance · -/= divider · t dump")
    } else {
        Log.info("FATAL-ish: tap creation failed even though trusted — will not retry (investigate)")
    }
}

/// Prompt for the grant at most once per boot. An untrusted process now exits and
/// is restarted by launchd (below), and a dialog on every restart would be noise.
func promptOncePerBoot() {
    let marker = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/tiling-wm-prompted")
    var boot = timeval()
    var size = MemoryLayout<timeval>.size
    sysctlbyname("kern.boottime", &boot, &size, nil, 0)
    let booted = Date(timeIntervalSince1970: TimeInterval(boot.tv_sec))
    let last = (try? marker.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    if let last, last > booted { return }
    FileManager.default.createFile(atPath: marker.path, contents: nil)
    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
}

if AXIsProcessTrusted() {
    Log.info("accessibility: already trusted")
    startUp()
} else {
    // Untrusted. Until 2026-10-21 this prompted and then waited for
    // com.apple.accessibility.api, which M0 found does not arrive on a real grant (no
    // "grant detected" in either machine's log, ever). The process stayed alive doing
    // nothing, so KeepAlive never restarted it, and the WM stayed dead until a manual
    // kickstart (2026-10-21). A fresh process does read a new grant correctly.
    //
    // So: re-check every 5 s, and once the grant is there, exit so launchd starts a
    // fresh process that comes up trusted. Whether AXIsProcessTrusted() changes inside
    // a running process is not verified, so after 60 s the process exits anyway and the
    // fresh one checks again. A bounded re-check, not an event: no event
    // reports the grant. It only runs while untrusted; a trusted WM does none of it.
    Log.info("accessibility: NOT trusted — grant in System Settings > Privacy & Security > Accessibility; the agent restarts by itself once granted")
    Log.info("accessibility: TCC checks the grant for \(resolvedPath)")
    promptOncePerBoot()
    let started = Date()
    func recheck(_ why: String) {
        if AXIsProcessTrusted() {
            Log.info("accessibility: granted (\(why)) — exiting so launchd starts a trusted process")
            exit(0)
        }
        if Date().timeIntervalSince(started) >= 60 {
            Log.info("accessibility: still not trusted after 60 s — exiting so launchd starts a fresh process to check again")
            exit(0)
        }
    }
    Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in recheck("re-check") }
    DistributedNotificationCenter.default().addObserver(
        forName: NSNotification.Name("com.apple.accessibility.api"), object: nil, queue: .main
    ) { _ in recheck("notification") }
}

app.run()
