// Overlay.swift — the tab indicator (SPEC P-1, two-column form).
//
// PLATFORM §1: nothing can be embedded, so the strip is a borderless,
// non-activating, click-through window the WM owns, drawn above tiled windows.
// One screen-sized overlay draws every column's strip — simpler than juggling a
// window per column.
//
// A column with several tabs gets one segment per tab (active bright, siblings
// dim) so count and position read at a glance. A column with a SINGLE window
// gets one unbroken bar, drawn only while that column has focus — with one
// window per side there is otherwise nothing on screen saying which side is
// selected. So: a bar is always present over the focused column, segmented
// exactly when it holds a stack. (SPEC §8.7 chose active-only; in practice a stack is invisible
// without seeing how many tabs exist — feasibility/practice wins, per §8's
// weight rule. Recorded there.)

import AppKit

struct StripSpec {
    let rect: CGRect      // column frame in AX (top-left origin) coordinates
    let count: Int
    let active: Int
    let focused: Bool     // is this the column holding keyboard focus?
}

private final class StripView: NSView {
    var strips: [StripSpec] = []
    var screenHeight: CGFloat = 0

    override func draw(_ dirtyRect: NSRect) {
        // .copy, not the default .sourceOver: compositing transparent black OVER
        // the old pixels leaves them exactly where they were. This only looked
        // right because AppKit erases a non-opaque window's dirty region for us —
        // do the erase honestly so it survives the view going layer-backed.
        NSGraphicsContext.current?.compositingOperation = .copy
        NSColor.clear.set()
        dirtyRect.fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        let thickness: CGFloat = 3
        let inset: CGFloat = 6      // clear of rounded corners
        let slotGap: CGFloat = 2

        for s in strips where s.count >= 1 {
            // AX (top-left) -> view/screen (bottom-left) coordinates.
            let top = screenHeight - s.rect.minY
            let usable = s.rect.width - inset * 2
            let slotW = usable / CGFloat(s.count)
            for i in 0..<s.count {
                let x = s.rect.minX + inset + CGFloat(i) * slotW
                let r = NSRect(x: x + slotGap / 2, y: top - thickness,
                               width: slotW - slotGap, height: thickness)
                // Two axes of emphasis: which tab is active within its column,
                // and which column has focus. An unfocused stack stays legible
                // (you can still see its tab count) but recedes.
                let alpha: CGFloat
                if s.focused {
                    alpha = (i == s.active) ? 1.0 : 0.22
                } else {
                    alpha = (i == s.active) ? 0.30 : 0.10
                }
                NSColor.white.withAlphaComponent(alpha).set()
                NSBezierPath(roundedRect: r, xRadius: thickness / 2, yRadius: thickness / 2).fill()
            }
        }
    }
}

final class Overlay {
    private var window: NSWindow?
    private let view = StripView()
    private var lastSignature = ""

    /// Take the strip off screen and drop the window entirely.
    ///
    /// Dropped, not just hidden: a window belongs to the space it was created on,
    /// and ordering a stale one front can yank the user back to that space. The
    /// next `update` builds a fresh window, which joins whatever space is active
    /// then — the reason this is safe to do on every switch.
    func hide() {
        window?.orderOut(nil)
        window = nil
        lastSignature = ""
    }

    private func ensureWindow() {
        guard window == nil, let screen = NSScreen.screens.first else { return }
        let w = NSWindow(contentRect: screen.frame, styleMask: .borderless,
                         backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true                 // click-through
        w.level = .floating                         // above tiles, below system chrome
        w.isReleasedWhenClosed = false              // ARC owns it; we recreate per space
        // NOT .canJoinAllSpaces / .stationary (2026-09-04). Those made one window
        // serve every space, which sounds simpler and is why it was written that
        // way — but a stationary all-spaces window does NOT slide with the space
        // switch. macOS sends activeSpaceDidChange only AFTER the switch, so for
        // the whole animation the WM has had no event yet and the previous space's
        // bar just hangs motionless over a sliding desktop. That is the flicker,
        // and no timing change can reach it. A plain single-space window slides
        // away with the space it belongs to, like the windows it labels.
        w.collectionBehavior = [.ignoresCycle]
        view.frame = NSRect(origin: .zero, size: screen.frame.size)
        view.screenHeight = screen.frame.height
        w.contentView = view
        w.orderFrontRegardless()
        window = w
    }

    /// Draw only when something actually changed (P-4: idle-quiet).
    func update(_ strips: [StripSpec]) {
        // Every field the drawing reads, or the strip goes stale where the
        // signature says nothing changed: minY and height place the bar vertically.
        let sig = strips.map { "\(Int($0.rect.minX)),\(Int($0.rect.minY)),\(Int($0.rect.width)),\(Int($0.rect.height)):\($0.count):\($0.active):\($0.focused)" }
            .joined(separator: "|")
        guard sig != lastSignature else { return }
        lastSignature = sig
        ensureWindow()
        view.strips = strips
        view.needsDisplay = true
        // A window built after a hide() is not on screen yet.
        if let w = window, !w.isVisible { w.orderFrontRegardless() }
    }
}
