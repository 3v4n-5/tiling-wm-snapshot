// twm-tests — test runner for the pure core (TWMCore, v0.3 two-column model).
// CLT ships no XCTest/Testing, so this is a plain executable; build.sh runs it
// and refuses to deploy on failure.

import CoreGraphics
import TWMCore

var failures = 0
var current = ""

func expect(_ cond: Bool, _ msg: String = "", line: Int = #line) {
    if !cond {
        failures += 1
        print("  FAIL [\(current)] line \(line)\(msg.isEmpty ? "" : ": \(msg)")")
    }
}

func test(_ name: String, _ body: () -> Void) {
    current = name
    body()
    print("  ok \(name)")
}

let area = CGRect(x: 0, y: 25, width: 1400, height: 875)

print("TWMCore tests (two-column model):")

test("lone window takes the full area") {
    var c = ColumnLayout()
    c.insert(1, focusedSide: nil)
    expect(c.frames(in: area)[1]! == area)
}

test("second window creates the center split; no gaps; partition exact") {
    var c = ColumnLayout()
    c.insert(1, focusedSide: nil)
    c.insert(2, focusedSide: .left)
    let fs = c.frames(in: area)
    expect(fs[1]!.minX == area.minX)
    expect(fs[2]!.maxX == area.maxX)
    expect(fs[1]!.maxX == fs[2]!.minX, "columns must touch (no gap)")
    expect(fs[1]!.height == area.height && fs[2]!.height == area.height)
    expect(fs[1]!.width + fs[2]!.width == area.width)
}

test("third window stacks on the focused side, end-entry, becomes active") {
    var c = ColumnLayout()
    c.insert(1, focusedSide: nil)     // left
    c.insert(2, focusedSide: .left)   // right (empty side first)
    c.insert(3, focusedSide: .right)
    expect(c.tabs(.right) == [2, 3])
    expect(c.activeWindow(.right) == 3)
    let fs = c.frames(in: area)
    expect(fs[2]! == fs[3]!, "stacked tabs share the column frame (I-2)")
}

test("cycle wraps both directions (SPEC 3.2)") {
    var c = ColumnLayout()
    c.insert(1, focusedSide: nil)
    c.insert(2, focusedSide: .left)
    for w: WindowID in [3, 4] { c.insert(w, focusedSide: .right) }
    expect(c.activeWindow(.right) == 4)
    c.cycle(.right, 1)
    expect(c.activeWindow(.right) == 2, "wrap forward to first")
    c.cycle(.right, -1)
    expect(c.activeWindow(.right) == 4, "wrap back to last")
    c.cycle(.left, 1)
    expect(c.activeWindow(.left) == 1, "single-tab cycle is a no-op")
}

test("remove: active follows the tab below; column empty -> survivor full width") {
    var c = ColumnLayout()
    c.insert(1, focusedSide: nil)
    c.insert(2, focusedSide: .left)
    c.insert(3, focusedSide: .right)
    c.remove(3)
    expect(c.activeWindow(.right) == 2)
    c.remove(2)
    expect(c.frames(in: area)[1]! == area, "lone survivor owns the area")
    c.remove(1)
    expect(c.isEmpty)
}

test("sendToOtherSide: end-entry + active; emptied side collapses") {
    var c = ColumnLayout()
    c.insert(1, focusedSide: nil)
    c.insert(2, focusedSide: .left)
    c.insert(3, focusedSide: .right)
    c.sendToOtherSide(1)              // left empties; all three on the right
    expect(c.tabs(.left).isEmpty)
    expect(c.tabs(.right) == [2, 3, 1])
    expect(c.activeWindow(.right) == 1)
    expect(c.frames(in: area)[1]! == area, "single occupied column -> full width")
}

test("reorder clamps at the ends") {
    var c = ColumnLayout()
    c.insert(1, focusedSide: nil)
    c.insert(2, focusedSide: .left)
    for w: WindowID in [3, 4] { c.insert(w, focusedSide: .right) }
    c.reorder(4, 1)                   // already last: no-op
    expect(c.tabs(.right) == [2, 3, 4])
    c.reorder(4, -1)
    expect(c.tabs(.right) == [2, 4, 3])
    expect(c.activeWindow(.right) == 4, "reordered window stays active")
}

test("ratio adjusts, clamps, balances") {
    var c = ColumnLayout()
    c.insert(1, focusedSide: nil)
    c.insert(2, focusedSide: .left)
    c.adjustRatio(by: 0.2)
    expect(abs(c.ratio - 0.7) < 0.001)
    for _ in 0..<10 { c.adjustRatio(by: 0.2) }
    expect(c.ratio <= 0.9)
    c.balance()
    expect(c.ratio == 0.5)
}

test("insert is idempotent; ops on absent windows are no-ops") {
    var c = ColumnLayout()
    c.insert(1, focusedSide: nil)
    c.insert(1, focusedSide: .right)
    expect(c.windows == [1])
    c.remove(99)
    c.sendToOtherSide(99)
    c.reorder(99, 1)
    c.setActive(99)
    expect(c.windows == [1])
}

test("step: walks through own stack, crosses at the boundary, ejects at the ends") {
    var c = ColumnLayout()
    c.insert(1, focusedSide: nil)          // L[1]
    c.insert(2, focusedSide: .left)        // R[2]
    c.insert(3, focusedSide: .right)       // R[2,3]
    // 1 is alone in left, at the end of its stack -> crosses to top of right
    c.step(1, forward: true)
    expect(c.tabs(.left).isEmpty)
    expect(c.tabs(.right) == [1, 2, 3])
    expect(c.activeWindow(.right) == 1)
    // keep walking down the right stack
    c.step(1, forward: true)
    expect(c.tabs(.right) == [2, 1, 3])
    c.step(1, forward: true)
    expect(c.tabs(.right) == [2, 3, 1])
    // Far east end of a stack, left column free: EJECT (SPEC 3.3 B3) — 1 tiles
    // east, the rest of the stack shifts west.
    c.step(1, forward: true)
    expect(c.tabs(.left) == [2, 3])
    expect(c.tabs(.right) == [1])
    expect(c.activeWindow(.right) == 1)
    // A lone tile at the edge has no stack to split: still a no-op (3.3 A3).
    c.step(1, forward: true)
    expect(c.tabs(.left) == [2, 3])
    expect(c.tabs(.right) == [1])
    // and back out the way it came
    c.step(1, forward: false)              // crosses to the bottom of the left stack
    expect(c.tabs(.left) == [2, 3, 1])
    expect(c.tabs(.right).isEmpty)
    for _ in 0..<2 { c.step(1, forward: false) }
    expect(c.tabs(.left) == [1, 2, 3])
    c.step(1, forward: false)              // far west end: eject west
    expect(c.tabs(.left) == [1])
    expect(c.tabs(.right) == [2, 3])
    c.step(1, forward: false)              // lone tile again: no-op
    expect(c.tabs(.left) == [1])
    expect(c.tabs(.right) == [2, 3])
}

test("eject swaps two stacked windows between columns (reported 2026-09-04)") {
    // The exact sequence: R focused, mod+Shift+Left three times.
    var c = ColumnLayout()
    c.insert(10, focusedSide: nil)         // L[10]
    c.insert(20, focusedSide: .left)       // R[20]
    c.step(20, forward: false)             // joins the left stack at its bottom
    expect(c.tabs(.left) == [10, 20])
    expect(c.tabs(.right).isEmpty)
    c.step(20, forward: false)             // walks up to the leftmost tab
    expect(c.tabs(.left) == [20, 10])
    c.step(20, forward: false)             // ejects: 20 tiles west, 10 shifts east
    expect(c.tabs(.left) == [20])
    expect(c.tabs(.right) == [10])
    expect(c.activeWindow(.left) == 20)
}

test("adoption keeps each window in the column it already sits in") {
    // Reconciling a screen that was already tiled (a WM restart, arriving on a
    // space) must reproduce it, not deal windows out by id: that swapped Live and
    // Ghostty between columns on every restart (2026-09-26).
    let left = CGRect(x: 0, y: 25, width: 700, height: 875)
    let right = CGRect(x: 700, y: 25, width: 700, height: 875)
    var c = ColumnLayout()
    c.adopt(30, at: right, in: area)
    c.adopt(10, at: left, in: area)
    c.adopt(20, at: left, in: area)
    expect(c.tabs(.left) == [10, 20])
    expect(c.tabs(.right) == [30])
    c.adopt(30, at: left, in: area)        // already placed: no move, no duplicate
    expect(c.tabs(.right) == [30])
}

test("adoption of full-width windows rebuilds one column") {
    var c = ColumnLayout()
    c.adopt(1, at: area, in: area)
    c.adopt(2, at: area, in: area)
    expect(c.tabs(.left) == [1, 2])
    expect(c.tabs(.right).isEmpty)
    expect(c.frames(in: area)[2]! == area)
}

test("zoom covers every window of both stacks (2026-11-17)") {
    var c = ColumnLayout()
    c.insert(1, focusedSide: nil)
    c.insert(2, focusedSide: nil)
    c.insert(3, focusedSide: .left)      // left stack [1, 3]
    let fs = c.frames(in: area, zoomed: true)
    expect(fs.count == 3)
    for w: WindowID in [1, 2, 3] { expect(fs[w]! == area, "window \(w) covers the area") }
    c.cycle(.left, 1)
    c.step(3, forward: true)             // walk a window across while zoomed
    expect(c.frames(in: area, zoomed: true).values.allSatisfy { $0 == area })
    expect(c.frames(in: area, zoomed: false) == c.frames(in: area))
}

if failures > 0 {
    print("FAILED: \(failures) assertion(s)")
    exit(1)
}
print("ALL PASS")
