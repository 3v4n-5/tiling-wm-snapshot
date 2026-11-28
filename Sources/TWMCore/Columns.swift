// Columns.swift — the pure layout core, v0.3 model (SPEC pivot 2026-08-30).
//
// Two columns, one center split, each column a STACK of tabs (ordered, one
// active). A lone occupied column takes the full area; the second window
// creates the split; further windows join the focused column's stack at the
// end and become active (§8.2/§8.6 end-entry). No gaps, no padding. Pure —
// no AppKit/AX; every operation is a value mutation, unit-tested.

import CoreGraphics

public typealias WindowID = UInt32

public enum Side {
    case left, right
    public var other: Side { self == .left ? .right : .left }
}

public struct ColumnLayout: Equatable {
    private var cols: [Side: [WindowID]] = [.left: [], .right: []]
    private var active: [Side: Int] = [.left: 0, .right: 0]
    public private(set) var ratio: CGFloat = 0.5

    public init() {}

    // ---- queries -----------------------------------------------------------

    public var windows: [WindowID] { cols[.left]! + cols[.right]! }
    public var isEmpty: Bool { windows.isEmpty }

    public func tabs(_ s: Side) -> [WindowID] { cols[s]! }

    public func side(of w: WindowID) -> Side? {
        if cols[.left]!.contains(w) { return .left }
        if cols[.right]!.contains(w) { return .right }
        return nil
    }

    public func activeWindow(_ s: Side) -> WindowID? {
        let c = cols[s]!
        guard !c.isEmpty else { return nil }
        return c[min(active[s]!, c.count - 1)]
    }

    /// Frames: every tab of a column shares the column's frame. One occupied
    /// column -> full area; both -> center split at `ratio`, no gaps.
    public func frames(in area: CGRect) -> [WindowID: CGRect] {
        let l = cols[.left]!, r = cols[.right]!
        var out: [WindowID: CGRect] = [:]
        func fill(_ ws: [WindowID], _ rect: CGRect) {
            for w in ws { out[w] = rect }
        }
        switch (l.isEmpty, r.isEmpty) {
        case (true, true): break
        case (false, true): fill(l, area)
        case (true, false): fill(r, area)
        case (false, false):
            let wL = (area.width * ratio).rounded()
            fill(l, CGRect(x: area.minX, y: area.minY, width: wL, height: area.height))
            fill(r, CGRect(x: area.minX + wL, y: area.minY, width: area.width - wL, height: area.height))
        }
        return out
    }

    /// Frames with the space zoomed (SPEC 3.9): every window of both stacks takes
    /// the whole area, so switching stacks or cycling tabs is a raise, never a resize.
    public func frames(in area: CGRect, zoomed: Bool) -> [WindowID: CGRect] {
        guard zoomed else { return frames(in: area) }
        var out: [WindowID: CGRect] = [:]
        for s: Side in [.left, .right] { for w in cols[s]! { out[w] = area } }
        return out
    }

    // ---- membership --------------------------------------------------------

    /// Insert: first window -> left (full width via frames); second -> the
    /// empty side; after that -> the given (focused) side's stack, appended at
    /// the end and made active.
    public mutating func insert(_ w: WindowID, focusedSide: Side?) {
        guard side(of: w) == nil else { return }
        let target: Side
        if cols[.left]!.isEmpty { target = .left }
        else if cols[.right]!.isEmpty { target = .right }
        else { target = focusedSide ?? .left }
        cols[target]!.append(w)
        active[target] = cols[target]!.count - 1
    }

    /// Adoption insert: join the column the window already sits in, judged by its
    /// centre (a full-width window, a lone column's, counts as left). Used when
    /// reconciling an existing screen — a WM restart, arriving on a space — which
    /// must reproduce what is there. Dealing windows out to the emptier column
    /// instead swapped windows between columns on every restart (2026-09-26).
    public mutating func adopt(_ w: WindowID, at frame: CGRect, in area: CGRect) {
        guard side(of: w) == nil else { return }
        let target: Side = frame.midX > area.midX + 1 ? .right : .left
        cols[target]!.append(w)
        active[target] = cols[target]!.count - 1
    }

    public mutating func remove(_ w: WindowID) {
        guard let s = side(of: w), let i = cols[s]!.firstIndex(of: w) else { return }
        cols[s]!.remove(at: i)
        let a = active[s]!
        if a >= i && a > 0 { active[s] = a - 1 }   // keep pointing at the tab below (SPEC 3.7)
    }

    // ---- tab ops -----------------------------------------------------------

    /// Cycle the active tab of a side by ±1, wrapping (SPEC 3.2).
    public mutating func cycle(_ s: Side, _ delta: Int) {
        let n = cols[s]!.count
        guard n > 1 else { return }
        active[s] = ((active[s]! + delta) % n + n) % n
    }

    public mutating func setActive(_ w: WindowID) {
        guard let s = side(of: w), let i = cols[s]!.firstIndex(of: w) else { return }
        active[s] = i
    }

    /// Traversal (SPEC §3.3's "walk a window through the layout", two-column
    /// form): treat both stacks as one ordered path — left tabs top→bottom,
    /// then right tabs top→bottom. One step per press: within a stack it
    /// reorders; at a stack boundary it crosses into the other column (entering
    /// at the NEAR edge, so continued presses keep walking the same way).
    ///
    /// At a far end the window EJECTS (§3.3 B3): the stack's slot splits, the
    /// ejected window tiles on that side and the rest of the stack shifts to the
    /// other column. Eject-west from the leftmost tab of a left stack leaves the
    /// window on the left and the stack on the right, so two stacked windows swap
    /// columns rather than the press doing nothing.
    ///
    /// Two limits, both from the two-column model rather than from §3.3:
    ///   - a LONE tile at the edge is still a no-op (§3.3 A3, decision §8.3) —
    ///     there is no stack to split;
    ///   - ejecting needs the other column free, since a third column cannot exist.
    /// This is the only window-move binding needed.
    public mutating func step(_ w: WindowID, forward: Bool) {
        guard let s = side(of: w), let i = cols[s]!.firstIndex(of: w) else { return }
        let n = cols[s]!.count
        if forward {
            if i < n - 1 {                       // walk down this stack
                cols[s]!.swapAt(i, i + 1)
                active[s] = i + 1
            } else if s == .left {               // cross into the right stack, at its top
                cols[.left]!.remove(at: i)
                cols[.right]!.insert(w, at: 0)
                active[.right] = 0
                active[.left] = max(0, min(active[.left]!, cols[.left]!.count - 1))
            } else if n >= 2, cols[.left]!.isEmpty {
                // Far east end of a right-hand stack: eject east (§3.3 B3).
                cols[.right]!.remove(at: i)
                cols[.left] = cols[.right]!
                cols[.right] = [w]
                active[.left] = 0
                active[.right] = 0
            }                                    // else: lone tile at the edge — no-op (A3)
        } else {
            if i > 0 {                           // walk up this stack
                cols[s]!.swapAt(i, i - 1)
                active[s] = i - 1
            } else if s == .right {              // cross into the left stack, at its bottom
                cols[.right]!.remove(at: i)
                cols[.left]!.append(w)
                active[.left] = cols[.left]!.count - 1
                active[.right] = max(0, min(active[.right]!, cols[.right]!.count - 1))
            } else if n >= 2, cols[.right]!.isEmpty {
                // Far west end of a left-hand stack: eject west (§3.3 B3).
                cols[.left]!.remove(at: i)
                cols[.right] = cols[.left]!
                cols[.left] = [w]
                active[.left] = 0
                active[.right] = 0
            }                                    // else: lone tile at the edge — no-op (A3)
        }
    }

    /// Send a window to the other column (end-entry, becomes active there).
    public mutating func sendToOtherSide(_ w: WindowID) {
        guard let s = side(of: w) else { return }
        remove(w)
        let t = s.other
        cols[t]!.append(w)
        active[t] = cols[t]!.count - 1
    }

    /// Reorder within the stack by ±1; clamped at the ends (no wrap).
    public mutating func reorder(_ w: WindowID, _ delta: Int) {
        guard let s = side(of: w), let i = cols[s]!.firstIndex(of: w) else { return }
        let j = i + delta
        guard j >= 0, j < cols[s]!.count else { return }
        cols[s]!.swapAt(i, j)
        active[s] = j
    }

    // ---- divider -----------------------------------------------------------

    public mutating func adjustRatio(by delta: CGFloat) {
        ratio = min(0.9, max(0.1, ratio + delta))
    }

    public mutating func balance() { ratio = 0.5 }
}
