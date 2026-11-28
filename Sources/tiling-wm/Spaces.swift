// Spaces.swift — read-only M1 slice of the SpacesPort (DESIGN §3).
//
// Wraps the private SkyLight calls the spike validated. M1 uses only the
// queries (list/current) to annotate the world model and to verify the
// space-change *event* source; switching (goto + Dock nudge) arrives at M3.
// Private symbols resolved with dlsym — no private-framework link step.

import CoreGraphics
import Foundation

struct Space {
    let id: UInt64
    let isUser: Bool      // type 0 = user space; others are fullscreen apps etc.
    let isCurrent: Bool
    let display: String
}

enum Spaces {
    private typealias MainConnFn = @convention(c) () -> Int32
    private typealias CopySpacesFn = @convention(c) (Int32) -> Unmanaged<CFArray>

    private static let handle = dlopen(
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)

    private static func sym<T>(_ name: String, _ type: T.Type) -> T? {
        guard let h = handle, let p = dlsym(h, name) else { return nil }
        return unsafeBitCast(p, to: type)
    }

    private typealias SpacesForWindowsFn = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias SetSpaceFn = @convention(c) (Int32, CFString, UInt64) -> Void

    private static let mainConn = sym("CGSMainConnectionID", MainConnFn.self)
    private static let spacesForWindows = sym("CGSCopySpacesForWindows", SpacesForWindowsFn.self)
    private static let copySpaces = sym("CGSCopyManagedDisplaySpaces", CopySpacesFn.self)
    private static let setSpace = sym("CGSManagedDisplaySetCurrentSpace", SetSpaceFn.self)

    static var available: Bool { mainConn != nil && copySpaces != nil }

    static func list() -> [Space] {
        guard let mainConn, let copySpaces else { return [] }
        let displays = copySpaces(mainConn()).takeRetainedValue() as? [[String: Any]] ?? []
        var out: [Space] = []
        for disp in displays {
            let uuid = disp["Display Identifier"] as? String ?? "Main"
            let cur = ((disp["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? UInt64)
                ?? ((disp["Current Space"] as? [String: Any])?["id64"] as? UInt64) ?? 0
            for sp in disp["Spaces"] as? [[String: Any]] ?? [] {
                let id = (sp["ManagedSpaceID"] as? UInt64) ?? (sp["id64"] as? UInt64) ?? 0
                out.append(Space(id: id, isUser: (sp["type"] as? Int ?? -1) == 0,
                                 isCurrent: id == cur, display: uuid))
            }
        }
        return out
    }

    /// Which space(s) a window actually lives on. `CGWindowList`'s
    /// `optionOnScreenOnly` is NOT space-scoped — it reported windows from other
    /// spaces, so reconciliation adopted them into the wrong layout and shoved
    /// them around on every space switch. This asks the window server directly.
    /// (Windows set to appear on all spaces return several ids.)
    static func spaces(ofWindow id: CGWindowID) -> [UInt64] {
        guard let mainConn, let spacesForWindows else { return [] }
        let query = [NSNumber(value: id)] as CFArray
        guard let res = spacesForWindows(mainConn(), 7 /* all spaces */, query)?
            .takeRetainedValue() as? [NSNumber] else { return [] }
        return res.map { $0.uint64Value }
    }

    /// User spaces in Mission Control order — index 1 is workspace 1.
    static func userSpaces() -> [Space] { list().filter(\.isUser) }

    /// Switch to a space (spike-proven: unprivileged, SIP on, ~3ms).
    /// UNBOUND by choice (2026-09-03): macOS's own Ctrl+arrows does this, and
    /// using the OS path sidesteps the Dock desync a programmatic switch causes.
    /// Kept because it is the validated mechanism if we ever need it back.
    static func goto(index: Int) {
        let us = userSpaces()
        guard index >= 1, index <= us.count, let mainConn, let setSpace else { return }
        let t = us[index - 1]
        guard !t.isCurrent else { return }
        setSpace(mainConn(), t.display as CFString, t.id)
    }

    static func currentID() -> UInt64 {
        list().first(where: { $0.isCurrent })?.id ?? 0
    }

    /// Is this one of the user's own spaces, or a native-fullscreen app's?
    ///
    /// A fullscreen app (Ableton, a fullscreen browser) gets a space of its own that
    /// macOS manages entirely: one window, no menu bar, nothing to tile and nothing
    /// to label. Measured 2026-09-04 with Live fullscreen — that space reported
    /// type 4 while all ten ordinary spaces reported 0. Unknown ids answer `true`,
    /// so a lookup failure leaves the WM managing rather than silently inert.
    static func isUser(space id: UInt64) -> Bool {
        list().first(where: { $0.id == id })?.isUser ?? true
    }
}
