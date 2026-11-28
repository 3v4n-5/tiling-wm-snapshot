// World.swift — the OBSERVED world (M1).
//
// This is not yet SPEC's abstract machine — that pure layout core arrives at
// M2. This is the sensor-fed picture of reality the core will be reconciled
// against: which windows exist, where they are, what's focused. Mutated only
// on the main thread (DESIGN §2's single logical thread).
//
// Deliberately no window titles: the dump goes to a plaintext log and app
// name + window id + geometry is enough to debug layout.

import CoreGraphics
import Foundation

struct ObservedWindow {
    let id: CGWindowID
    let pid: pid_t
    let app: String
    var frame: CGRect
    var minimized: Bool
    var focused: Bool
}

final class World {
    private(set) var windows: [CGWindowID: ObservedWindow] = [:]
    private(set) var currentSpace: UInt64 = 0
    /// Kept apart from the per-window flags: an app can report a window focused before
    /// that window is tracked, and a flag on a window that did not exist yet was simply
    /// lost — the WM saw no focus at all and $mod+Shift+space did nothing (2026-09-26).
    private var focusedID: CGWindowID?

    func upsert(_ w: ObservedWindow) {
        var w = w
        w.focused = (w.id == focusedID)
        windows[w.id] = w
    }

    func remove(id: CGWindowID) {
        windows.removeValue(forKey: id)
    }

    /// Drop entries for windows that no longer exist anywhere (any space).
    /// AX destroy notifications are unreliable — missed ones leave phantoms that
    /// hold layout slots and make real windows look like they vanish.
    func purge(keeping live: Set<CGWindowID>) -> [CGWindowID] {
        let dead = windows.keys.filter { !live.contains($0) }
        for id in dead { windows.removeValue(forKey: id) }
        return dead
    }

    func removeApp(pid: pid_t) {
        windows = windows.filter { $0.value.pid != pid }
    }

    func setFrame(id: CGWindowID, _ frame: CGRect) {
        windows[id]?.frame = frame
    }

    func setMinimized(id: CGWindowID, _ m: Bool) {
        windows[id]?.minimized = m
    }

    func setFocus(id: CGWindowID?) {
        focusedID = id
        for k in windows.keys { windows[k]?.focused = (k == id) }
    }

    func setCurrentSpace(_ s: UInt64) {
        currentSpace = s
    }

    var focusedWindow: ObservedWindow? {
        windows.values.first(where: { $0.focused })
    }

    func dump() -> String {
        let spaces = Spaces.list()
        var lines = ["world: \(windows.count) windows · space id=\(currentSpace) · \(spaces.filter(\.isUser).count) user spaces"]
        for w in windows.values.sorted(by: { ($0.app, $0.id) < ($1.app, $1.id) }) {
            let f = w.frame
            lines.append(String(
                format: "  %@%@ id=%u pid=%d (%.0f,%.0f %.0fx%.0f)%@",
                w.focused ? "* " : "  ", w.app, w.id, w.pid,
                f.origin.x, f.origin.y, f.width, f.height,
                w.minimized ? " [min]" : ""))
        }
        return lines.joined(separator: "\n")
    }
}
