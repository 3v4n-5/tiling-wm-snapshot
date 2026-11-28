// Manager.swift — v0.3: two columns of stacks (SPEC pivot 2026-08-30).
//
// Owns one ColumnLayout per space, reduces sensor events and key commands
// into it, converges the screen. Main-runloop-serial (I-6). frameChanged is
// ignored structurally (echoes of our writes / user drags). Only genuinely
// resizable windows tile; size-locked or deny-listed apps float untouched at
// their stock size. Windows the window server keeps ABOVE the
// normal layer — picture-in-picture, HUD panels — are never touched at all.

import AppKit
import ApplicationServices
import TWMCore

enum WMCommand {
    case focus(Dir), move(Dir)          // $mod+arrows, $mod+Shift+arrows
    case cycleTab(Bool)                 // $mod+Tab / $mod+Shift+Tab (true = next)
    case fullscreen                     // $mod+f
    case floatToggle                    // $mod+Shift+space
    case launch(String)                 // $mod+Return / i / o / Shift+z
    case grow, shrink, balance, dump
}

enum Dir { case west, east, north, south }

final class Manager {
    private let world: World
    private let sensors: Sensors
    private var layouts: [UInt64: ColumnLayout] = [:]
    private var tileable: Set<CGWindowID> = []
    private let overlay = Overlay()
    /// Windows the user pulled out of the layout ($mod+Shift+space) — left where
    /// they are, never written (SPEC 3.8).
    private var floated: Set<CGWindowID> = []
    /// Auto-floated windows already centred once (never fight a manual move).
    private var centered: Set<CGWindowID> = []
    /// Windows the WM must not manage at all: not tiled, not centred, not moved.
    /// See `admit` — these are the ones the window server keeps above the normal
    /// layer (picture-in-picture, HUD panels).
    private var ignored: Set<CGWindowID> = []
    /// False while the sensors report the windows that already exist at launch. Placing
    /// those one by one as new windows put the first at full width and whichever came
    /// first on the left, reshuffling the screen on every restart; `start` adopts them
    /// all at once, where they already sit (2026-09-26).
    private var started = false
    /// Zoomed spaces (SPEC 3.9): every window of both stacks covers the whole area,
    /// tree untouched, and $mod+←/→ switches stacks by raising. Zoom per column left
    /// the other stack at tile size beneath, so focusing it showed a half-width window
    /// over the zoomed one (2026-11-17).
    private var zoomed: Set<UInt64> = []
    private var isZoomed: Bool { zoomed.contains(world.currentSpace) }

    /// Apps that float regardless of what AX claims about resizability.
    private static let alwaysFloat: Set<String> = [
        "System Settings", "System Information", "Finder", "Calculator",
        "IINA",
    ]

    init(world: World, sensors: Sensors) {
        self.world = world
        self.sensors = sensors
        sensors.onEvent = { [weak self] e in self?.handle(e) }
    }

    func start() {
        currentSpaceIsUser = Spaces.isUser(space: world.currentSpace)
        started = true
        adoptCurrentSpace()
        realize()
        Log.info("manager: space \(world.currentSpace) — tiled L\(layout.tabs(.left)) R\(layout.tabs(.right))")
    }

    // ---- per-space layout ---------------------------------------------------

    private var layout: ColumnLayout {
        get { layouts[world.currentSpace] ?? ColumnLayout() }
        set {
            layouts[world.currentSpace] = newValue
            // A zoomed space that empties loses its zoom, so the next window to
            // land there is not born fullscreen.
            if newValue.tabs(.left).isEmpty && newValue.tabs(.right).isEmpty {
                zoomed.remove(world.currentSpace)
            }
        }
    }

    /// Tiling area in AX coords: the screen's visibleFrame. No padding (v0.3).
    private var area: CGRect {
        guard let scr = NSScreen.screens.first else { return .zero }
        let vis = scr.visibleFrame
        return CGRect(x: vis.minX,
                      y: scr.frame.maxY - vis.maxY,
                      width: vis.width,
                      height: vis.height)
    }

    /// SPEC 3.8: a floated window is a centred medium box — NOT its old column
    /// frame, which would just cover the other stack. Tunable.
    private var floatRect: CGRect {
        let a = area
        let w = (a.width * 0.62).rounded()
        let h = (a.height * 0.72).rounded()
        return CGRect(x: (a.minX + (a.width - w) / 2).rounded(),
                      y: (a.minY + (a.height - h) / 2).rounded(),
                      width: w, height: h)
    }

    /// Where a window we do not manage goes on the rare occasion we are asked to
    /// place one anyway ($mod+Shift+space, or evicting one we had already tiled):
    /// small, and in the top-right corner. 16:9, because everything
    /// that lands here is a video.
    private var pipRect: CGRect {
        let a = area
        let w = min(480, (a.width * 0.3)).rounded()
        let h = (w * 9 / 16).rounded()
        let margin: CGFloat = 12
        return CGRect(x: (a.maxX - w - margin).rounded(),
                      y: (a.minY + margin).rounded(),
                      width: w, height: h)
    }

    /// Place an auto-floated window (Finder, System Settings, …) at the SAME
    /// centred box a manually floated window gets — one consistent "floating
    /// window" size across the system. Apps that refuse the size (genuinely
    /// size-locked panels) are simply centred at whatever size they insisted on,
    /// so nothing ends up half off a column.
    private func placeFloating(_ id: CGWindowID) {
        guard let el = sensors.element(for: id) else { return }
        let target = floatRect
        Realizer.setFrame(el, target)

        // Did it take the size? Read AX back rather than trusting the write.
        var sizeRef: CFTypeRef?
        var got = CGSize.zero
        AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef)
        if let s = sizeRef, CFGetTypeID(s) == AXValueGetTypeID() {
            AXValueGetValue(s as! AXValue, .cgSize, &got)
        }
        if abs(got.width - target.width) > 2 || abs(got.height - target.height) > 2,
           got.width > 1, got.height > 1 {
            let a = area
            let r = CGRect(x: (a.minX + (a.width - got.width) / 2).rounded(),
                           y: (a.minY + (a.height - got.height) / 2).rounded(),
                           width: got.width, height: got.height)
            Realizer.setFrame(el, r)
            world.setFrame(id: id, r)
        } else {
            world.setFrame(id: id, target)
        }
    }

    // ---- admission ----------------------------------------------------------

    /// Drop layout members that are gone or no longer on this space. Run before
    /// every insert: a stale member in the other column silently turns a lone
    /// window into a half-width one.
    private func pruneGhosts() {
        var l = layout
        var dropped: [WindowID] = []
        for id in l.windows
        where world.windows[id] == nil || !Spaces.spaces(ofWindow: id).contains(world.currentSpace) {
            l.remove(id)
            dropped.append(id)
        }
        guard !dropped.isEmpty else { return }
        layout = l
        Log.info("  pruned stale layout members \(dropped)")
    }

    /// Three outcomes, not two. Treating "not ready yet" as "float" is why
    /// Notes opened floating: an app's window can report a placeholder frame (or
    /// no AX element yet) for a moment after creation, and a premature verdict
    /// stuck it in the float set forever.
    private enum Admission { case tile, float, ignore, unknown }

    private func admit(_ w: ObservedWindow) -> Admission {
        if ignored.contains(w.id) { return .ignore }
        // Above the normal window layer = the window server is already treating it
        // as furniture that floats over everything: picture-in-picture, HUD panels,
        // system overlays. Nothing about AX says so — measured 2026-09-04, Chrome's
        // document-PiP window (the one Zoom on the web opens when you leave its tab)
        // reports subrole AXStandardWindow with a settable size, exactly like a real
        // window, and was being tiled into a half-screen column. Its layer is 3.
        //
        // A VETO WHEN KNOWN, never a gate when unknown. The first version of this
        // returned .unknown when the layer could not be read, which read as harmless
        // and was not: `CGWindowListCopyWindowInfo(.optionIncludingWindow, id)` only
        // answers for a window that is currently ON SCREEN (measured — an existing
        // off-screen window comes back EMPTY from it and layer 0 from a full scan),
        // so every freshly created window returned .unknown before any AX check ran.
        // The retries could then never reach .tile, admission fell through to the
        // size-settable fallback, and Chrome and Notes — which report their size as
        // un-settable for a beat after opening — opened floating. That is the exact
        // bug the tri-state was introduced to fix, reintroduced by a nil.
        if let layer = Self.windowLayer(w.id), layer != 0 {
            ignored.insert(w.id)
            Log.info("  \(w.app)#\(w.id) is on layer \(layer) — left alone")
            return .ignore
        }
        if floated.contains(w.id) { return .float }
        if tileable.contains(w.id) { return .tile }
        if Self.alwaysFloat.contains(w.app) { return .float }
        guard let el = sensors.element(for: w.id) else { return .unknown }

        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &value)
        guard let sub = value as? String else { return .unknown }      // not ready
        // Not a document window: a menu, dropdown, popover, tooltip or dialog. The app
        // placed it next to whatever opened it, so the WM must not move it. Floating it
        // sent it through placeFloating, which put every Ableton dropdown in a 62% × 72%
        // box in the middle of the screen (408 of them in the log by 2026-09-24).
        guard sub == kAXStandardWindowSubrole as String else {
            ignored.insert(w.id)
            Log.info("  \(w.app)#\(w.id) is \(sub) — left alone")
            return .ignore
        }

        // NOT conclusive yet: Chrome (and others) report size as un-settable for
        // a beat after the window appears. Calling that a float is what put
        // Chrome in a floating box. Re-checked conclusively after the retries.
        guard Self.sizeSettable(el) else { return .unknown }

        // Read the CURRENT size from AX — the world copy is from creation time.
        var sizeRef: CFTypeRef?
        var size = CGSize.zero
        AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef)
        if let s = sizeRef, CFGetTypeID(s) == AXValueGetTypeID() {
            AXValueGetValue(s as! AXValue, .cgSize, &size)
        }
        // Helper/placeholder windows (Ghostty churns 64x64 ones) aren't content —
        // but "too small" alone is not proof of a float; it may just be early.
        guard size.width >= 200, size.height >= 150 else { return .unknown }

        tileable.insert(w.id)
        return .tile
    }

    /// The window server's layer for a window: 0 for an ordinary one, higher for
    /// anything that floats above them. nil means "no answer" — the cheap lookup only
    /// covers windows that are on screen — and must never be read as "ordinary" or as
    /// "wait and ask again". Callers veto on a known non-zero layer and otherwise carry on.
    private static func windowLayer(_ id: CGWindowID) -> Int? {
        let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]] ?? []
        return info.first?[kCGWindowLayer as String] as? Int
    }

    /// The same question asked of the whole window list, which answers for off-screen
    /// windows too. It walks every window in the session, so it is only for the slow path:
    /// a window that has exhausted its retries and is about to be tiled by default.
    private static func windowLayerByScan(_ id: CGWindowID) -> Int? {
        let info = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        for d in info where (d[kCGWindowNumber as String] as? UInt32) == id {
            return d[kCGWindowLayer as String] as? Int
        }
        return nil
    }

    private static func sizeSettable(_ el: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(el, kAXSizeAttribute as CFString, &settable)
        return settable.boolValue
    }

    private func isTileable(_ w: ObservedWindow) -> Bool { admit(w) == .tile }

    /// Decide a new window's fate, retrying briefly while the app is still
    /// setting the window up. Bounded: 4 tries over ~1s, then give up and float.
    private func admitAndPlace(_ id: CGWindowID, attempt: Int) {
        guard currentSpaceIsUser else { return }
        guard let w = world.windows[id], !w.minimized else { return }
        switch admit(w) {
        case .ignore:
            evict(id)
        case .tile:
            // Only a window on THIS space joins this space's layout. Chrome opens a new
            // window beside its last-used one, which may be on another display or in a fullscreen
            // space; admitting it here wrote a frame it could never take, twice, and the
            // refusal count then blocked it (2026-09-26). It stays tileable, so adoption
            // picks it up if it later lands here. An empty answer is a window the server
            // has not placed yet: ask again.
            let spaces = Spaces.spaces(ofWindow: id)
            guard spaces.contains(world.currentSpace) else {
                if spaces.isEmpty && attempt < 4 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                        self?.admitAndPlace(id, attempt: attempt + 1)
                    }
                } else {
                    Log.info("  \(w.app)#\(id) is on another space \(spaces) — not tiled here")
                }
                return
            }
            pruneGhosts()
            var l = layout
            // A window found by the rescan after a space switch is not new: it is
            // already on screen in some column, and must join that one. Inserting it
            // as new dealt the space's windows out in AX order, which swapped the
            // columns on the first visit to every space after a restart (2026-09-28).
            if adopting {
                writeAttempts[id] = nil
                l.adopt(id, at: w.frame, in: area)
            } else {
                insert(id, into: &l)
            }
            layout = l
            Log.info("  + \(w.app)#\(id) -> \(l.side(of: id).map { "\($0)" } ?? "?") (L\(l.tabs(.left)) R\(l.tabs(.right)))\(adopting ? " (adopted)" : "")")
            realize()
            focusIfRequested(w)
        case .unknown where attempt < 4:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.admitAndPlace(id, attempt: attempt + 1)
            }
        case .unknown:
            // Retries are done: decide conclusively. Only a window that STILL
            // refuses to be resized is a float — everything else tiles, because
            // this is a tiling window manager and "didn't answer in time" is not
            // evidence of anything.
            // Last chance to notice furniture, and the one place worth paying for the
            // authoritative answer: this window is about to be tiled by default, and the
            // cheap lookup cannot see an off-screen one.
            if let layer = Self.windowLayerByScan(id), layer != 0 {
                ignored.insert(id)
                Log.info("  \(w.app)#\(id) is on layer \(layer) — left alone")
                evict(id)
                return
            }
            if let el = sensors.element(for: id), !Self.sizeSettable(el) {
                guard !centered.contains(id) else { return }
                centered.insert(id)
                Log.info("  + \(w.app)#\(id) -> float (size-locked after retries)")
                placeFloating(id)
                return
            }
            tileable.insert(id)
            guard Spaces.spaces(ofWindow: id).contains(world.currentSpace) else {
                Log.info("  \(w.app)#\(id) is on another space — not tiled here")
                return
            }
            pruneGhosts()
            var l = layout
            insert(id, into: &l)
            layout = l
            Log.info("  + \(w.app)#\(id) -> \(l.side(of: id).map { "\($0)" } ?? "?") (tiled by default after retries)")
            realize()
            focusIfRequested(w)
        case .float:
            guard !centered.contains(id) else { return }
            centered.insert(id)
            Log.info("  + \(w.app)#\(id) -> float")
            placeFloating(id)
        }
    }

    /// Take a window we must not manage out of the layout, if it ever got in.
    ///
    /// Only then is it moved, and only once: it is holding a column frame, so
    /// "leave it alone" would leave it half the screen. Everywhere else an ignored
    /// window is never written to — a PiP window opens at the size the app chose
    /// and keeps it.
    private func evict(_ id: CGWindowID) {
        tileable.remove(id)
        guard layout.side(of: id) != nil else { return }
        var l = layout
        l.remove(id)
        layout = l
        if let el = sensors.element(for: id) {
            let r = pipRect
            Log.info("  evicted \(world.windows[id]?.app ?? "?")#\(id) from the layout -> \(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height))")
            Realizer.setFrame(el, r)
            world.setFrame(id: id, r)
        }
        realize()
    }

    // ---- events -------------------------------------------------------------

    private func handle(_ e: SensorEvent) {
        switch e {
        case .windowAdded(let w):
            guard started, !w.minimized else { return }
            admitAndPlace(w.id, attempt: 0)
        case .windowRemoved(let id):
            tileable.remove(id)
            floated.remove(id)
            ignored.remove(id)
            guard let s = layout.side(of: id) else { return }
            let wasFocused = world.focusedWindow?.id == id || world.focusedWindow == nil
            var l = layout
            l.remove(id)
            layout = l
            realize()
            // SPEC 3.7: focus lands on the tab beneath the closed one (the model's
            // active pointer already stepped back), else the other column.
            if wasFocused {
                if let next = layout.activeWindow(s) ?? layout.activeWindow(s.other) {
                    focusWindow(next)
                }
            }
        case .minimizedChanged(let id, let mini):
            var l = layout
            if mini {
                guard l.side(of: id) != nil else { return }
                l.remove(id)
            } else {
                guard let w = world.windows[id], isTileable(w), l.side(of: id) == nil else { return }
                insert(id, into: &l)
            }
            layout = l
            realize()
        case .spaceChanged:
            // Draw the bar NOW, from the layout this space already had. The 0.35s
            // settle below exists because the window LIST is unreliable
            // mid-transition — but the layout we remembered for this space is not,
            // and gating the strip on that timer is what made the bar arrive a
            // third of a second after every workspace switch (measured 2026-09-04:
            // SPACE CHANGED 19:37:41.122 -> overlay draw 19:37:41.503).
            // Hide the strip for the length of the switch, and show it again only
            // once the animation is over.
            //
            // The overlay window is .canJoinAllSpaces + .stationary, so it does NOT
            // slide with the space — it hangs still over a moving desktop. Leaving
            // the old space's bar up (the original behaviour) showed the wrong
            // column for ~350ms; drawing the new space's bar at once (the first fix
            // here) put it on screen before the windows it labels had arrived. Both
            // read as a flicker, because mid-animation NEITHER bar is correct.
            currentSpaceIsUser = Spaces.isUser(space: world.currentSpace)
            overlay.hide()
            spaceGen += 1
            let gen = spaceGen
            // Bring the strip back as soon as the slide is over, from the layout we
            // already hold for this space. If the reconcile below turns up something
            // different it redraws then — but it usually agrees, so this is normally
            // the only draw.
            DispatchQueue.main.asyncAfter(deadline: .now() + Manager.stripReturn) { [weak self] in
                guard let self, self.spaceGen == gen else { return }
                self.refreshOverlay()
            }
            // Mid-transition the window list is unreliable (windows appear to
            // vanish, then come back) — let the switch settle, then reconcile once.

            DispatchQueue.main.asyncAfter(deadline: .now() + Manager.spaceSettle) { [weak self] in
                guard let self, self.spaceGen == gen else { return }
                self.adopting = true
                self.sensors.rescanAll()
                self.adoptCurrentSpace()
                self.adopting = false
                // Focus still points at whatever we left behind on the old space.
                // Re-read it before drawing, or focusedSide() is nil and a space with
                // one window per column draws no bar at all.
                if let front = NSWorkspace.shared.frontmostApplication {
                    self.sensors.refreshFocus(pid: front.processIdentifier)
                }
                self.realize()
                Log.info("space settled: L\(self.layout.tabs(.left)) R\(self.layout.tabs(.right))")
            }
        case .appsChanged:
            guard started else { return }
            adoptCurrentSpace()
            realize()
        case .focusChanged(let id):
            // Passive: remember the active tab. NEVER adopt/realize here — doing
            // work on every focus change made each window switch visibly refight
            // the layout (v0.3.1 lesson). Adoption drift is caught by space/app
            // events and the chord (mod+T re-adopts as well as dumps).
            //
            // A window that is not in THIS space's layout — a float, or one living
            // on another space that macOS still reports focus for — says nothing
            // about which column is selected. Redrawing on it is what blanked the
            // bar and brought it back a beat later (measured 2026-09-04:
            // overlay[focusChanged#15323]: '...:1:0:true' -> '' while on space 1204,
            // where 15323 does not live).
            guard layout.side(of: id) != nil else { return }
            var l = layout
            l.setActive(id)
            layout = l
            noteFocus(id)
            refreshOverlay()   // focus moved: re-emphasise the strips
        case .frameChanged(let id):
            noteForeignMove(id)
        }
    }

    /// Reconcile the current space's layout against reality (AXWindows only
    /// reports the current space; windows appear/vanish across switches).
    private func adoptCurrentSpace() {
        // A fullscreen app owns its space outright. Tiling its window means writing
        // frames to something macOS is already sizing, and the layout we would build
        // is what put a tab strip over it.
        guard currentSpaceIsUser else { return }
        let dead = world.purge(keeping: Self.allWindowIDs())
        if !dead.isEmpty { Log.info("purged \(dead.count) phantom window(s): \(dead)") }
        for id in dead { tileable.remove(id); centered.remove(id); floated.remove(id); ignored.remove(id) }
        let onScreen = Self.onScreenWindowIDs()
        var l = layout
        // Ground truth: a layout member that is no longer a real on-screen window
        // on this space is a ghost (closed window whose destroy event we missed —
        // AX hands back a dead element that fails id lookup). Ghosts are why a
        // column kept its width after its last window closed. Occluded stack tabs
        // ARE in this list, so cycling still works.
        for id in l.windows where world.windows[id] == nil
            || !Spaces.spaces(ofWindow: id).contains(world.currentSpace) {
            l.remove(id)
        }
        // Sorted for determinism (dictionary order is arbitrary), and each window
        // joins the column it already sits in, so a reconcile reproduces the screen
        // instead of rearranging it.
        for w in world.windows.values.sorted(by: { $0.id < $1.id })
        where onScreen.contains(w.id) && Spaces.spaces(ofWindow: w.id).contains(world.currentSpace)
            && !w.minimized && l.side(of: w.id) == nil && isTileable(w) {
            writeAttempts[w.id] = nil
            l.adopt(w.id, at: w.frame, in: area)
        }
        layout = l
    }

    /// Every window the window server knows about, on every space.
    private static func allWindowIDs() -> Set<CGWindowID> {
        let info = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var out: Set<CGWindowID> = []
        for d in info {
            if let n = d[kCGWindowNumber as String] as? UInt32 { out.insert(n) }
        }
        return out
    }

    private static func onScreenWindowIDs() -> Set<CGWindowID> {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                              kCGNullWindowID) as? [[String: Any]] ?? []
        var out: Set<CGWindowID> = []
        for d in info where (d[kCGWindowLayer as String] as? Int) == 0 {
            if let n = d[kCGWindowNumber as String] as? UInt32 { out.insert(n) }
        }
        return out
    }

    /// The column the user is in, per space. Sticky on purpose: a float, a panel
    /// or one of Ghostty's phantom windows taking focus does not mean the user
    /// left the column. Deriving the side from world focus alone let any of those
    /// drop it to nil for a beat, which blanked the focused column's bar and then
    /// restored it — the flicker (2026-09-04).
    private var lastSide: [UInt64: Side] = [:]

    private func noteFocus(_ id: WindowID) {
        if let s = layout.side(of: id) { lastSide[world.currentSpace] = s }
    }

    private func focusedSide() -> Side? {
        if let f = world.focusedWindow, let s = layout.side(of: f.id) { return s }
        if let s = lastSide[world.currentSpace], !layout.tabs(s).isEmpty { return s }
        // Nothing remembered for this space yet (first visit since launch). If only
        // one column holds windows, that is unambiguously where focus is — better
        // than nil, which draws no bar at all.
        let l = layout.tabs(.left), r = layout.tabs(.right)
        if !l.isEmpty && r.isEmpty { return .left }
        if l.isEmpty && !r.isEmpty { return .right }
        return nil
    }

    // ---- realization --------------------------------------------------------

    private var reconcileGen = 0
    private var spaceGen = 0
    /// How long after a space change to wait before trusting the window list. The
    /// rescan is why this exists: mid-transition windows appear to vanish and come
    /// back. Nothing visual depends on it.
    private static let spaceSettle: TimeInterval = 0.35
    /// How long before the strip comes back. Deliberately separate and much shorter:
    /// the bar needs only the layout this space already had — which was right when we
    /// left it — not the rescan. Tying the two together made the bar wait on work it
    /// never needed. Lower this if it still feels slow; the settle above is the one
    /// that must not be rushed.
    private static let stripReturn: TimeInterval = 0.18
    /// True while a bulk rescan is inserting windows one at a time. Each insert used
    /// to realize immediately, so a space switch drew the strip once per window
    /// discovered — a one-window full-width bar, then the real two-column one 39ms
    /// later (measured 2026-09-04). Collapse them into the single realize that
    /// follows the rescan.
    private var adopting = false
    /// Whether the current space is the user's own rather than a fullscreen app's.
    /// Cached per space change, not asked per draw: the answer is a window-server
    /// round trip and `refreshOverlay` runs on every focus change.
    private var currentSpaceIsUser = true
    private var writeAttempts: [CGWindowID: (CGRect, Int)] = [:]
    /// When $mod+o last asked Chrome for a window. Chrome shows the new window but
    /// leaves its old main window key — with a video fullscreen on a second display,
    /// typing went there (measured 2026-09-26). The window that
    /// answers this request is focused by the WM when it tiles.
    private var browserRequested: Date?

    /// When applyFrames last moved each window.
    private var lastWrite: [CGWindowID: Date] = [:]
    /// Tiled windows already reported as moved by something else, until the WM writes
    /// them again: one line per incident, not one per drag event.
    private var reportedMoves: Set<CGWindowID> = []

    /// Log a tiled window that has left its tile when the WM did not move it. Evidence
    /// only, no correction: windows were seen out of place on arriving at a space and
    /// the log could not say what had moved them (2026-09-26).
    private func noteForeignMove(_ id: CGWindowID) {
        guard let target = layout.frames(in: area, zoomed: isZoomed)[id],
              let w = world.windows[id] else { return }
        if let t = lastWrite[id], Date().timeIntervalSince(t) < 1 { return }
        let f = w.frame
        guard abs(f.minX - target.minX) > 2 || abs(f.minY - target.minY) > 2
            || abs(f.width - target.width) > 2 || abs(f.height - target.height) > 2 else {
            reportedMoves.remove(id)   // back in its tile: the next move is a new incident
            return
        }
        guard reportedMoves.insert(id).inserted else { return }
        Log.info("  moved, not by the WM: \(w.app)#\(id) now (\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height))), tile (\(Int(target.minX)),\(Int(target.minY)) \(Int(target.width))x\(Int(target.height)))")
    }

    private func focusIfRequested(_ w: ObservedWindow) {
        guard w.app == "Google Chrome", let t = browserRequested,
              Date().timeIntervalSince(t) < 3 else { return }
        browserRequested = nil
        focusWindow(w.id)
    }

    /// Put a window into a layout. Clears its refusal count first: that count exists
    /// to stop the settle pass rewriting a window forever, and one left over from an
    /// earlier placement blocked every later placement at the same frame — a Chrome
    /// window that once failed two writes could never be tiled again (2026-09-26).
    private func insert(_ id: CGWindowID, into l: inout ColumnLayout) {
        writeAttempts[id] = nil
        l.insert(id, focusedSide: focusedSide())
    }

    private func realize() {
        guard !adopting else { return }
        let wrote = applyFrames()
        refreshOverlay()
        // Only chase a settle pass when we actually moved something, and quickly.
        // Scheduling it unconditionally (at 0.3s) is what made every window
        // switch look like the WM was "thinking" before deciding.
        guard wrote else { return }
        reconcileGen += 1
        let gen = reconcileGen
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self, self.reconcileGen == gen else { return }
            _ = self.applyFrames()
        }
    }

    /// Tab strips for columns holding a stack.
    private func refreshOverlay() {
        // No strip on a fullscreen app's space (2026-09-04): there is one
        // window, no columns, and nothing the bar could tell you.
        guard currentSpaceIsUser else { overlay.update([]); return }
        var fs = layout.frames(in: area)
        let focused = focusedSide()
        var strips: [StripSpec] = []

        // Zoomed (SPEC 3.9): both stacks cover the whole area and the focused one is
        // on top, so only its strip is drawn — stretched to match what is on screen.
        // Cycling tabs stays zoomed (3.2), so the strip must keep tracking the stack
        // rather than vanishing.
        if isZoomed {
            if let zs = focused, let a = layout.activeWindow(zs),
               let idx = layout.tabs(zs).firstIndex(of: a) {
                let tabs = layout.tabs(zs)
                overlay.update([StripSpec(rect: area, count: tabs.count,
                                          active: idx, focused: true)])
            } else {
                overlay.update([])
            }
            return
        }

        for s: Side in [.left, .right] {
            let tabs = layout.tabs(s)
            // Stacks always draw; a lone window draws only while focused, where
            // the bar is the "this column is selected" cue.
            guard !tabs.isEmpty, tabs.count >= 2 || s == focused,
                  let a = layout.activeWindow(s),
                  let rect = fs[tabs[0]], let idx = tabs.firstIndex(of: a) else { continue }
            strips.append(StripSpec(rect: rect, count: tabs.count, active: idx,
                                    focused: s == focused))
        }
        overlay.update(strips)
    }

    @discardableResult
    private func applyFrames() -> Bool {
        var wrote = false
        for (id, r) in layout.frames(in: area, zoomed: isZoomed) {
            guard let el = sensors.element(for: id) else { continue }
            var posRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            var pos = CGPoint.zero
            var size = CGSize.zero
            AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef)
            AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef)
            if let p = posRef, CFGetTypeID(p) == AXValueGetTypeID() { AXValueGetValue(p as! AXValue, .cgPoint, &pos) }
            if let s = sizeRef, CFGetTypeID(s) == AXValueGetTypeID() { AXValueGetValue(s as! AXValue, .cgSize, &size) }
            if abs(pos.x - r.minX) > 1.5 || abs(pos.y - r.minY) > 1.5 ||
               abs(size.width - r.width) > 1.5 || abs(size.height - r.height) > 1.5 {
                // A window that refuses its frame twice is left alone until its
                // target changes — endless rewrites are what "jumping windows"
                // look like (proto-quirks-table; real min-size handling at M5).
                if let (lastR, n) = writeAttempts[id], lastR == r, n >= 2 { continue }
                let n = (writeAttempts[id]?.0 == r) ? (writeAttempts[id]!.1 + 1) : 1
                writeAttempts[id] = (r, n)
                Log.info("  write \(world.windows[id]?.app ?? "?")#\(id): (\(Int(pos.x)),\(Int(pos.y)) \(Int(size.width))x\(Int(size.height))) -> (\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height)))")
                Realizer.setFrame(el, r)
                world.setFrame(id: id, r)
                lastWrite[id] = Date()
                reportedMoves.remove(id)
                wrote = true
            }
        }
        return wrote
    }

    // ---- commands -----------------------------------------------------------

    func handle(_ c: WMCommand) {
        Log.info("cmd: \(c)  [focus=\(world.focusedWindow.map { "\($0.app)#\($0.id)" } ?? "none") side=\(String(describing: focusedSide()))]")
        switch c {
        case .dump:
            adopting = true
            sensors.rescanAll()
            adoptCurrentSpace()
            adopting = false
            realize()
            let l = layout
            Log.info("dump:\n" + world.dump()
                + "\ncolumns[\(world.currentSpace)]: L\(l.tabs(.left)) aL=\(String(describing: l.activeWindow(.left))) · R\(l.tabs(.right)) aR=\(String(describing: l.activeWindow(.right))) · ratio=\(l.ratio) · zoomed=\(isZoomed)")
        case .focus(let d):
            switch d {
            case .west, .east:
                guard let w = layout.activeWindow(d == .west ? .left : .right) else { return }
                focusWindow(w)
            case .north, .south:
                // No vertical geometry in the two-column model — ↑/↓ cycle the
                // focused column's tabs (same as Tab / Shift+Tab).
                guard let s = focusedSide() else { fallbackFocus(); return }
                var l = layout
                l.cycle(s, d == .north ? -1 : 1)
                layout = l
                if let w = layout.activeWindow(s) { focusWindow(w); realize() }
            }
        case .move(let d):
            guard let f = world.focusedWindow?.id, layout.side(of: f) != nil else { return }
            var l = layout
            switch d {
            case .west, .east:
                // Walk the window one step along the layout path: through its own
                // stack, across into the other column at the near edge, through
                // that stack, stopping at the far ends. Repeated presses "drag"
                // it anywhere with one binding.
                l.step(f, forward: d == .east)
            case .north, .south:
                l.reorder(f, d == .north ? -1 : 1)
            }
            layout = l
            realize()
            focusWindow(f)
        case .cycleTab(let next):
            guard let s = focusedSide() ?? (layout.tabs(.left).count > 1 ? .left : (layout.tabs(.right).count > 1 ? .right : nil)) else { return }
            var l = layout
            l.cycle(s, next ? 1 : -1)
            layout = l
            if let w = layout.activeWindow(s) { focusWindow(w); realize() }
        case .fullscreen:
            guard let f = world.focusedWindow?.id, layout.side(of: f) != nil else { return }
            if !zoomed.insert(world.currentSpace).inserted { zoomed.remove(world.currentSpace) }
            realize()
            focusWindow(f)
        case .floatToggle:
            guard let f = world.focusedWindow?.id else { return }
            // A window we never manage: $mod+Shift+space is the one way to ask for
            // it to be placed, and the place is the small top-right box.
            if ignored.contains(f) {
                guard let el = sensors.element(for: f) else { return }
                let r = pipRect
                Log.info("  forced \(world.windows[f]?.app ?? "?")#\(f) -> \(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height))")
                Realizer.setFrame(el, r)
                world.setFrame(id: f, r)
                AXUIElementPerformAction(el, kAXRaiseAction as CFString)
                return
            }
            var l = layout
            if l.side(of: f) == nil {
                // floating → tiled (SPEC 3.8). Any window outside the layout is floating
                // here: one the user floated, one that floated on its own (Finder, a
                // size-locked panel), or one admission passed over because it opened on
                // another space. Only the first kind used to count, so the others were
                // floated again instead of tiled.
                guard Spaces.spaces(ofWindow: f).contains(world.currentSpace) else {
                    Log.info("  \(world.windows[f]?.app ?? "?")#\(f) is not on this space — not tiled")
                    return
                }
                guard let el = sensors.element(for: f), Self.sizeSettable(el) else {
                    Log.info("  \(world.windows[f]?.app ?? "?")#\(f) cannot be resized — stays floating")
                    return
                }
                floated.remove(f)
                tileable.insert(f)
                insert(f, into: &l)
                Log.info("  \(world.windows[f]?.app ?? "?")#\(f) -> tiled (L\(l.tabs(.left)) R\(l.tabs(.right)))")
            } else {
                floated.insert(f)
                tileable.remove(f)
                l.remove(f)
                if let el = sensors.element(for: f) {
                    let r = floatRect
                    Realizer.setFrame(el, r)
                    world.setFrame(id: f, r)
                    AXUIElementPerformAction(el, kAXRaiseAction as CFString)   // floats sit above tiles (I-4)
                }
            }
            layout = l
            realize()
        case .launch(let what):
            // Chrome is asked to open the window where it will tile (ChromeBridge);
            // `open` below is the fallback when the extension is not there to ask.
            if what == "browser", let r = nextTileFrame() {
                browserRequested = Date()
                ChromeBridge.newWindow(r) { ok in
                    DispatchQueue.main.async {
                        if ok {
                            Log.info("  browser: Chrome opened a window at \(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height))")
                        } else {
                            Log.info("  browser: extension did not answer — falling back to open")
                            self.browserRequested = nil
                            Manager.open(["-na", "Google Chrome", "--args", "--new-window"])
                        }
                    }
                }
                return
            }
            let cmd: [String]
            switch what {
            case "terminal": cmd = ["-na", "Ghostty"]
            // `-n` so $mod+i is always a *new* empty window rather than raising the one that
            // is already open — the same shape as the browser below, and what SPEC §5 asks
            // for. The name is unambiguous here, unlike "Notes", which always resolved to
            // Apple's however the app was titled.
            case "editor":   cmd = ["-na", "Visual Studio Code", "--args", "--new-window"]
            case "browser":  cmd = ["-na", "Google Chrome", "--args", "--new-window"]
            default:         cmd = ["-a", "Finder"]
            }
            Manager.open(cmd)
        case .grow:
            adjustRatioTowardFocus(0.05)
        case .shrink:
            adjustRatioTowardFocus(-0.05)
        case .balance:
            var l = layout
            l.balance()
            layout = l
            realize()
        }
    }

    private static func open(_ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = args
        try? p.run()
    }

    /// Where the next window admitted on this space will tile: admission's own insert,
    /// made on a copy of the layout. nil on a fullscreen app's space, which has no tiles.
    private func nextTileFrame() -> CGRect? {
        guard currentSpaceIsUser else { return nil }
        var l = layout
        let probe = WindowID.max
        l.insert(probe, focusedSide: focusedSide())
        return l.frames(in: area)[probe]
    }

    /// grow = focused column takes more of the width; shrink = less.
    private func adjustRatioTowardFocus(_ delta: CGFloat) {
        guard let s = focusedSide() else { return }
        var l = layout
        l.adjustRatio(by: s == .left ? delta : -delta)
        layout = l
        realize()
    }

    private func fallbackFocus() {
        if let w = layout.activeWindow(.left) ?? layout.activeWindow(.right) { focusWindow(w) }
    }

    private func focusWindow(_ id: WindowID) {
        guard let w = world.windows[id], let el = sensors.element(for: id) else { return }
        world.setFocus(id: id)
        var l = layout
        l.setActive(id)
        layout = l
        noteFocus(id)
        // Draw BEFORE the AX writes, not after. activate / setMain / raise are each
        // synchronous IPC into the target app and hold the main thread until it
        // answers — measured at up to 12ms for one activate. Drawing after them is
        // what made the bar trail the keypress.
        refreshOverlay()
        Realizer.focus(el, pid: w.pid, frame: layout.frames(in: area, zoomed: isZoomed)[id] ?? w.frame)
    }
}
