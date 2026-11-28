# Design — architecture of the rebuild

Third document of the set. `SPEC.md` (v0.2) says what the system does; `PLATFORM.md`
says what macOS permits; this says how the two meet. Inputs: all nine §8 decisions
resolved as defaults, the passed Spaces spike (`spike/spaces.swift`), and the stock
baseline the teardown produced (SIP fully enabled, one future Accessibility grant).

Feasibility outranks preference everywhere, per SPEC §8's weight rule.

---

## 1. Shape of the thing

**One long-lived Swift application** (menu-bar-less agent, `LSUIElement`), started by a
launchd agent, holding exactly one privilege: an Accessibility grant. No SIP changes, no
scripting additions, no helper daemons, no split-brain across processes — the input
layer, layout engine, and renderer live in one process precisely because the old rice's
worst bug families (H1, H5, H12) were seams between processes.

**Language: Swift.** The substrate is AX/AppKit/CoreGraphics — all native Swift APIs;
the spike already validated the CLT-only toolchain on this machine. A Rust core was
considered and rejected: every interesting call crosses into ObjC anyway, and the FFI
seam would cost more than the language buys. (The layout core is kept pure partly so
this decision could be revisited without rewriting behaviour.)

## 2. The core split: model owns truth

```
                 ┌──────────────────────────────────────────────┐
   events  ──────►  SENSORS         normalized events            │
 (AX, spaces,    │  (AX observers, space source, wake/unlock)   │
  input, wake)   └───────────────┬──────────────────────────────┘
                                 ▼
                 ┌──────────────────────────────────────────────┐
   keys    ──────►  CORE (pure)   SPEC's abstract machine:      │
 (event tap)     │  tree · containers · ops · invariants · arm  │
                 └───────────────┬──────────────────────────────┘
                        desired state (frames, order, layers, focus)
                                 ▼
                 ┌──────────────────────────────────────────────┐
                 │  REALIZATION   diff desired vs observed,      │
                 │  (AX writes)   converge idempotently          │
                 └───────────────┬──────────────────────────────┘
                                 ▼
                 ┌──────────────────────────────────────────────┐
                 │  PRESENTATION  overlay windows: tab strip,    │
                 │                arm cue (event-driven, P-4)    │
                 └──────────────────────────────────────────────┘
```

- **Core** is a pure Swift module implementing SPEC §1–§3 verbatim: the tree,
  containers, the fifteen operations, the invariants. It imports nothing from AppKit.
  Every operation is a synchronous function `(State, Command) -> State` — I-6 atomicity
  is free because the model, not the screen, is the truth. This module gets exhaustive
  unit tests (the traversal property, collapse rules, focus outcomes) that run without
  a GUI session — most of the spec's behaviour is provable before a single window moves.
- **Realization** makes reality converge on the model: enumerate actual AX windows,
  diff frames/order/layer/focus against desired, apply the minimal writes. Idempotent
  by construction, so a lost event or a stubborn window costs a re-converge, not a
  corrupted state. All platform ugliness (animations, Electron lag, settle detection)
  is quarantined here and never leaks upward.
- **Sensors** turn the platform's event zoo into one normalized stream: window
  created/destroyed/moved/resized/focused (AXObserver + NSWorkspace), space changed,
  display changed, wake/unlock. External mutations (user drags a window, an app
  resizes itself) arrive as events and are *reduced into the model* per policy — the
  model is updated, then realization converges the rest of the screen around it.
- **Presentation** draws what the model says: the active-tab segment (§8.7
  active-only — deliberately cheap: no live title tracking), the arm cue, optionally a
  focus border. Overlays are borderless, non-activating, click-through windows the WM
  owns (PLATFORM §1: tabs must be overlays; nothing can be embedded).

**Single logical thread.** Commands and events funnel into one serial actor; each is
processed to completion (reduce → realize → render) before the next. This is what makes
observers "see only pre/post states" (I-6) without any of the old FFM-suppression
choreography.

## 3. The ports (narrow, swappable seams)

Two platform mechanisms are known-fragile and get wrapped behind minimal protocols:

- **SpacesPort** — `list() / current() / goto(id) / observeChanges()`. Implementation A
  (validated by the spike): private `CGSManagedDisplaySetCurrentSpace` + a Dock-state
  nudge after each switch (the spike's caveat 1: first gesture glitches without it —
  the hs.spaces trick). Implementation B (fallback, never built unless A breaks on an
  OS update): AeroSpace-style off-screen parking. Nothing outside the port knows which
  is live.
- **InputPort** — the CGEvent tap owning every WM binding and modal state (arm, resize
  mode), with single-fire-per-physical-press semantics (§8.9). Hard requirement from
  PLATFORM §7: macOS invalidates event taps across sleep/lock, so the port registers
  for wake/unlock and re-arms; a watchdog restores the tap if it dies any other way.
  It runs on its own thread and run loop, never main: every keystroke in the session
  waits for its callback, so a stalled main thread would freeze the keyboard.
  `$mod` is intentionally undecided (SPEC §5 note): the port maps *chords → commands*
  from a table, so the mod-key collision discussion changes data, not architecture.

## 4. Hard problems, named strategies

| Problem | Strategy |
|---|---|
| Min-size for R-1 admission (AX exposes none) | On first sighting of an (app, window-role) pair: write the target frame, observe what sticks, record the delta in a **quirks table** (data file, per H10's lesson — never code branches). Admission uses recorded min-size when known, optimistic-tile-then-observe when not. |
| Window-move animation jank (PLATFORM §6) | Measure first (spike-style) on real apps. Mitigations in order: batch all frame writes per converge; write size-then-position in one AX transaction where possible; try the per-app "enhanced user interface" AX disable trick. Accept what remains — every AX WM lives with some. |
| Space-change events (spike caveat 2) | First job of the sensors layer: verify `activeSpaceDidChangeNotification` fires in a real app context. If not, fall back to an SLS connection notification; polling is not an acceptable event model. |
| Stacks | Same-frame windows, active one raised — layering derived from model state (I-4), recomputed on every converge. No per-window sub-layer bookkeeping anywhere. |
| Hover-to-focus + focus-to-pointer (§1.3) | Mouse-moved events from the existing event tap (no extra polling); command-driven focus warps the pointer via `CGWarpMouseCursorPosition`. Both directions live in the same actor, so they cannot race (the entire H1 family stays dead). |
| Workspace-local birth (I-10) | Launch commands record the invoking space; the window-created sensor event carries its space; realization moves a mis-parked window home as part of its *first* converge — same behaviour as H9, but as one reconcile step instead of a 4s poll. |

## 5. Build order

Each milestone leaves the machine strictly more usable than the day before — after the
teardown it had no WM at all, so partial value ships early. Order:

- **M0 — skeleton.** App + launchd agent + Accessibility grant + event tap that logs.
  Proves the permission story and H2 re-arm on this exact machine.
- **M1 — see the world.** Sensors + model populated from reality; a debug dump that
  matches what's on screen. Verify the space-change event source here.
- **M2 — tiling.** Core ops: split/tile placement, focus(dir), move(dir) between
  tiles, resize, balance. Realization converges frames. This alone replaces the
  biggest daily loss from the teardown.
- **M3 — workspaces.** SpacesPort A + Dock nudge; workspace_focus / move_to_workspace.
- **M4 — stacks.** Containers with N≥2, cycle, join/eject/reorder, the traversal
  property, the active-tab overlay.
- **M5 — the rest of the spec.** Float toggle + R-1 admission + quirks table, zoom,
  close semantics, arm cue, pointer ops.
- **M6 — hardening.** Wake/lock soak, Electron quirks, animation tuning, battery
  audit (zero work at rest), then the `$mod`/bindings discussion and
  final keymap.

Tests ride along: core unit tests from M2, plus a scripted integration harness
(spawn dummy windows, drive commands, assert AX geometry) from M3.

## 6. Open items (deliberately)

1. `$mod` key + full binding map — dedicated discussion at M6 (SPEC §5 note;
   per-combo swallow-vs-yield table needed).
2. Space-change event source — resolved empirically at M1.
3. Name of the binary/app — currently "tiling-wm"; pick before M0 ships a bundle id.
4. Multi-display — out of scope for v1 (§8.1/§8.3); the model keeps Display as a
   first-class object so it's an extension, not a rewrite.

---

*Drafted 2026-08-30, immediately after the Spaces spike passed.*
