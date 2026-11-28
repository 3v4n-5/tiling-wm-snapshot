// spaces.swift — SPIKE: can we drive native Spaces from an unprivileged process,
// with SIP fully enabled, and does the switch feel acceptable?
//
// This is the feasibility question PLATFORM.md §8 says to answer before any real
// building. Two candidate mechanisms are testable here:
//
//   1. `goto` — direct private CGS call (CGSManagedDisplaySetCurrentSpace via
//      SkyLight). No permissions needed at all. Known risk: on recent macOS this
//      can visually switch while leaving the Dock's idea of the current space
//      stale (desync) — check Mission Control afterwards.
//   2. `key`  — synthesize the native Ctrl+<n> Mission Control shortcut via
//      CGEvent. Uses the OS's own switching path (no desync possible), but needs
//      the shortcuts enabled in System Settings > Keyboard > Shortcuts > Mission
//      Control, and the terminal needs Accessibility to post events.
//
// Both routes report completion latency via NSWorkspace's
// activeSpaceDidChangeNotification, because a real WM must treat space switching
// as asynchronous-with-observable-completion (PLATFORM.md §4).
//
// Build:  swiftc spike/spaces.swift -o spike/spaces
// Usage:  spaces list | goto <1-based index> | key <1..9> | cycle [delay_s]
//
// Spike only — not the build. Private CGS symbols are resolved with dlsym so
// there is no private-framework link step.
//
// RESULT (2026-08-30, macOS 26.5 Tahoe, SIP fully enabled, Apple silicon):  PASS.
//   * `goto` (direct CGSManagedDisplaySetCurrentSpace): WORKS. 2-3ms to the
//     window server's current-space flip; visually fast. No SIP change, no permissions prompt.
//   * `key` (synthesized Ctrl+arrow): did NOT switch despite AXIsProcessTrusted
//     and the shortcuts being enabled — unresolved, but moot given `goto` works.
//     Keep as the first fallback candidate if a macOS update breaks the CGS call.
//   * Caveat 1 — Dock desync is REAL but mild: the first three-finger swipe
//     after a programmatic switch glitched, then recovered.
//     The Dock's gesture/Mission Control state lags the server-side flip.
//     Design item: after a CGS switch, nudge the Dock's state back in sync
//     (hs.spaces pairs CGS with Mission Control AX for exactly this reason),
//     or accept one glitchy gesture per programmatic switch.
//   * Caveat 2: NSWorkspace.activeSpaceDidChangeNotification never fired in
//     this CLI even during real switches — measurement here uses CGS polling
//     instead. Likely an app-context limitation of a bare CLI; the real WM (a
//     proper app with a runloop) must verify it receives a usable space-change
//     event and must NOT ship command-scoped polling as its event model.

import AppKit
import Foundation

// Without an app context, AppKit never delivers NSWorkspace notifications to a
// bare CLI — initialize one up front so the latency measurements are real.
_ = NSApplication.shared

// ---- private SkyLight symbols, resolved at runtime --------------------------

typealias CGSConnectionID = Int32

let skylight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)

func sym<T>(_ name: String, _ type: T.Type) -> T? {
    guard let handle = skylight, let p = dlsym(handle, name) else { return nil }
    return unsafeBitCast(p, to: type)
}

typealias MainConnFn = @convention(c) () -> CGSConnectionID
typealias CopySpacesFn = @convention(c) (CGSConnectionID) -> Unmanaged<CFArray>
typealias SetSpaceFn = @convention(c) (CGSConnectionID, CFString, UInt64) -> Void

let CGSMainConnectionID = sym("CGSMainConnectionID", MainConnFn.self)
let CGSCopyManagedDisplaySpaces = sym("CGSCopyManagedDisplaySpaces", CopySpacesFn.self)
let CGSManagedDisplaySetCurrentSpace = sym("CGSManagedDisplaySetCurrentSpace", SetSpaceFn.self)

// ---- space enumeration ------------------------------------------------------

struct SpaceInfo {
    let id: UInt64
    let type: Int          // 0 = user space, 4 = fullscreen app
    let isCurrent: Bool
    let displayUUID: String
}

func enumerateSpaces() -> [SpaceInfo] {
    guard let mainConn = CGSMainConnectionID, let copySpaces = CGSCopyManagedDisplaySpaces else {
        fputs("FATAL: SkyLight symbols unavailable\n", stderr)
        exit(2)
    }
    let cid = mainConn()
    let displays = copySpaces(cid).takeRetainedValue() as? [[String: Any]] ?? []
    var out: [SpaceInfo] = []
    for disp in displays {
        let uuid = disp["Display Identifier"] as? String ?? "Main"
        let current = ((disp["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? UInt64)
            ?? ((disp["Current Space"] as? [String: Any])?["id64"] as? UInt64) ?? 0
        for sp in disp["Spaces"] as? [[String: Any]] ?? [] {
            let id = (sp["ManagedSpaceID"] as? UInt64) ?? (sp["id64"] as? UInt64) ?? 0
            let type = sp["type"] as? Int ?? -1
            out.append(SpaceInfo(id: id, type: type, isCurrent: id == current, displayUUID: uuid))
        }
    }
    return out
}

// ---- completion observation -------------------------------------------------

func currentSpaceID() -> UInt64 {
    enumerateSpaces().first(where: { $0.isCurrent })?.id ?? 0
}

// Runs `action`, then polls the CGS current-space id until it changes (or
// timeout). Ground truth from the window server itself — no notification
// delivery dependency. 20ms polling is spike instrumentation only, scoped to
// the 3s after a command; the real WM still needs an event for this.
func timedSwitch(timeout: TimeInterval = 3.0, action: () -> Void) -> Double? {
    let before = currentSpaceID()
    let start = DispatchTime.now()
    action()
    while Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9 < timeout {
        if currentSpaceID() != before {
            return Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        }
        Thread.sleep(forTimeInterval: 0.02)
    }
    return nil
}

// ---- mechanism 1: direct CGS ------------------------------------------------

func gotoSpace(index: Int) {
    let spaces = enumerateSpaces().filter { $0.type == 0 }
    guard index >= 1, index <= spaces.count else {
        fputs("no such space index \(index) (have \(spaces.count) user spaces)\n", stderr)
        exit(1)
    }
    let target = spaces[index - 1]
    if target.isCurrent { print("already on space \(index)"); return }
    guard let mainConn = CGSMainConnectionID, let setSpace = CGSManagedDisplaySetCurrentSpace else {
        fputs("FATAL: SkyLight symbols unavailable\n", stderr); exit(2)
    }
    let cid = mainConn()
    let ms = timedSwitch {
        setSpace(cid, target.displayUUID as CFString, target.id)
    }
    if let ms {
        print(String(format: "CGS switch -> space %d complete in %.0f ms", index, ms))
    } else {
        print("CGS switch: NO activeSpaceDidChange within 3s — call likely ignored or desynced. Check Mission Control.")
    }
}

// ---- mechanism 2: synthesized native shortcut (Ctrl+<n>) --------------------

let digitKeycodes: [Int: CGKeyCode] = [1: 18, 2: 19, 3: 20, 4: 21, 5: 23, 6: 22, 7: 26, 8: 28, 9: 25]
let arrowKeycodes: [String: CGKeyCode] = ["left": 123, "right": 124]

func keySwitchCode(_ code: CGKeyCode, label: String) {
    if !AXIsProcessTrusted() {
        print("NOTE: process not Accessibility-trusted — the synthesized keypress will be dropped.")
        print("Grant the terminal Accessibility in System Settings and retry.")
    }
    let src = CGEventSource(stateID: .hidSystemState)
    let ms = timedSwitch {
        for down in [true, false] {
            guard let ev = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) else { continue }
            ev.flags = .maskControl
            ev.post(tap: .cghidEventTap)
        }
    }
    if let ms {
        print(String(format: "Ctrl+%@ switch complete in %.0f ms", label, ms))
    } else {
        print("Ctrl+\(label): NO activeSpaceDidChange within 3s — shortcut disabled in System Settings, no Accessibility, or already on that space.")
    }
}

func keySwitch(arg: String) {
    if let code = arrowKeycodes[arg] { keySwitchCode(code, label: arg); return }
    if let n = Int(arg), let code = digitKeycodes[n] { keySwitchCode(code, label: String(n)); return }
    fputs("key 1..9 | left | right\n", stderr); exit(1)
}

// ---- main -------------------------------------------------------------------

let args = CommandLine.arguments
switch args.count > 1 ? args[1] : "list" {
case "list":
    let spaces = enumerateSpaces()
    let users = spaces.filter { $0.type == 0 }
    for (i, sp) in users.enumerated() {
        print("space \(i + 1): id=\(sp.id)\(sp.isCurrent ? "  <- current" : "")")
    }
    let fs = spaces.filter { $0.type != 0 }
    if !fs.isEmpty { print("(+\(fs.count) fullscreen space(s))") }
case "goto":
    gotoSpace(index: Int(args.count > 2 ? args[2] : "") ?? 0)
case "key":
    keySwitch(arg: args.count > 2 ? args[2] : "")
case "watch":
    // Control experiment: print every space change the OS reports for 15s.
    // Switch spaces by hand (trackpad swipe / Ctrl+arrow) while this runs.
    print("watching activeSpaceDidChange for 15s — switch spaces by hand now…")
    let obs = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
    ) { _ in print("  -> space changed (\(Date()))") }
    CFRunLoopRunInMode(.defaultMode, 15, false)
    NSWorkspace.shared.notificationCenter.removeObserver(obs)
    print("watch done")
case "cycle":
    let delay = args.count > 2 ? (Double(args[2]) ?? 1.0) : 1.0
    let count = enumerateSpaces().filter { $0.type == 0 }.count
    guard count > 1 else { print("only \(count) user space — create more in Mission Control first"); exit(0) }
    print("cycling \(count) spaces via CGS, \(delay)s apart — watch the screen…")
    for i in 1...count {
        gotoSpace(index: i)
        Thread.sleep(forTimeInterval: delay)
    }
    gotoSpace(index: 1)
default:
    print("usage: spaces list | goto <i> | key <1-9> | cycle [delay_s]")
}
