# Tiling WM — Formal Specification v0.3

> **v0.3 LAYOUT PIVOT (2026-08-30, during M2 live testing).** The BSP tree is
> replaced by a fixed **two-column layout**: at most one split, down the center
> (adjustable ratio), one column per side, and **each column is a container/stack**
> (the §1.1 container semantics — ordered tabs, one active, N=1 fine). A lone tiled
> window takes the full area; the second window creates the split; further windows
> join the **focused** column's stack (end-entry, become active). Only genuinely
> resizable windows tile; size-locked windows (Finder, System Settings, …) float at
> their stock size and can be hidden. Key semantics: ←/→ focus across columns,
> ↑/↓ cycle tabs in the focused column, Shift+←/→ send window to the other column,
> Shift+↑/↓ reorder within the stack, −/= move the divider. **No gaps, no outer
> padding** (supersedes §6's 8px values). Everything below about
> containers, invariants, layering, admission, arms and presentation carries over;
> read §1.2's tree geometry and the BSP-specific operation details as superseded by
> this model. Rationale: the full BSP surface felt bad in practice and
> two-columns-of-stacks is the layout actually used.

Formalization of the window-management behaviour implemented by the yabai/skhd/Karabiner/
Hammerspoon setup this WM replaced (as of 2026-08-30). This is the **abstract machine**: a
state model, an operation set, and invariants that together fully determine the system's
behaviour — independent of macOS, yabai, or any implementation. It is the seed document
for a ground-up rebuild.

Three kinds of content are distinguished throughout:

- **Normative model** — the intended semantics, stated as if the system were built right.
- **`[HACK]`** — behaviour that exists in the current implementation only to work around
  yabai/macOS limitations. Recorded so we know what NOT to carry forward; each hack maps
  to a normative rule that replaces it.
- **`[DECISION — resolved §8.n]`** — a point where current behaviour was an *accident*
  of the implementation (unspecified or emergent) and the rebuild had to choose
  deliberately. All nine were resolved on 2026-08-30; each marker states the
  chosen behaviour, indexed in §8. They are defaults, not a contract — see the §8
  header for how much weight to give them against platform reality.

---

## 1. State model

### 1.1 Objects

```
System    ::= { displays: [Display], focus: WindowRef | none, mode: Mode, arm: Arm }
Display   ::= { rect: Rect, workspaces: [Workspace], visible: WorkspaceIndex }
Workspace ::= { tree: Node | empty, floats: [Window] }   -- addressed 1..10
Node      ::= Split | Container
Split     ::= { orientation: H | V, ratio: (0,1), first: Node, second: Node }
Container ::= { tabs: [Window] (ordered, len >= 1), active: TabIndex, zoomed: bool }
Window    ::= { id, app, resizable: bool, minSize: Size | unknown, urgent?, ... }
Mode      ::= default | resize
Arm       ::= none | { target: WindowRef, kind: split-h | split-v | stack }
```

Key modelling choices:

- **The leaf of the layout tree is a Container, not a Window.** A container with one tab
  *is* a plain tile; a container with N ≥ 2 tabs is a "stack". There is no separate tile
  vs. stack object and no special "stack of 1" state — tile and stack are the same thing
  at different N. (The current implementation distinguishes `stack-index 0` loose windows
  from `stack-index >= 1` tabs and has edge cases for lone tabs; the uniform container
  erases that whole class of edge case.)
- **Tabs are ordered left→right**, indices 1..N. This is *tab-bar* semantics (i3
  `tabbed`), not i3 `stacking`: all tabs share the container's frame; exactly the active
  tab is visible; the order is presentational (indicator slots) and navigational
  (reorder/eject), never geometric.
- **Zoom is a property of the workspace** (2026-11-17; was per container). A zoomed
  workspace renders every tab of every container at the full tiled area while each
  *retains its tree position*; switching containers or cycling tabs stays zoomed.
- **Floats live outside the tree.** A window is either exactly one tab of exactly one
  container, or exactly one member of its workspace's float set — never both, never
  neither (while it exists and is managed).
- **Arm is global, single, and observable.** At most one pending insertion directive
  exists system-wide, attached to a specific target window. It must be queryable by
  anything that renders state (indicator, cue).
  `[HACK]` today the arm lives inside yabai with *no query API*, so a mirror variable is
  kept in Karabiner and the two desync; arm/disarm are implemented as blind force-arm
  sequences (`--insert east; --insert stack` etc.) to be correct from any unknown state.
  The normative rule — *arm state is part of observable system state* — deletes all of
  that.

### 1.2 Geometry derivation

Layout geometry is a pure function of the tree — never stored, never patched:

```
frames(workspace) :
  area = display.rect minus outer padding (8px each side) minus reserved bars
  recurse: Split(H, r) divides width  r : (1-r) with an 8px gap between children
           Split(V, r) divides height r : (1-r) with an 8px gap
  Container -> its computed rect is the frame of ALL its tabs
  zoomed workspace -> every tab rendered at the full area instead (tree untouched)
```

Defaults: split ratio 0.5; orientation of a new split is `auto` (split the longer side);
new content becomes the **second child** (i3 convention: new window appears after/right/
below); gaps and padding 8px.

### 1.3 Focus

- Exactly one focused window at any time (or none if the visible workspace is empty).
- Focusing a container means focusing its **active tab**; the active tab is remembered
  per container across focus departures, workspace switches, and workspace moves.
- **Pointer–focus coupling** (both directions, this is deliberate):
  - *hover-to-focus*: moving the pointer into a window's frame focuses it ("autofocus" —
    focus on hover without raising).
  - *focus-to-pointer*: any command that changes focus warps the pointer into the newly
    focused window. This keeps the two authorities consistent — without it a stationary
    pointer over an old window would snap focus back on the next pointer twitch.

---

## 2. Invariants

These must hold in every *observable* state (i.e. between operations — see I-6).

- **I-1 · Partition.** The frames of a non-zoomed workspace's containers tile the
  workspace area exactly: pairwise disjoint, gaps as specified, no spill outside the
  area.
- **I-2 · Frame coherence.** Every tab of a container has exactly the container's frame.
  (The current system can violate this when an app's minimum size exceeds the container
  frame — a "broken stack". The normative system makes this impossible via I-3 + R-1.)
- **I-3 · Min-size respect.** No operation may produce a layout in which any container's
  frame is smaller than the largest minimum size among its tabs. Resize steps clamp;
  admission (R-1) filters windows that could never fit.
- **I-4 · Layering.** Top to bottom: focused container's active tab (when zoomed) →
  floating windows → tiled containers. A newly-arrived state (zoom toggled, float toggled, window deminimized,
  tab cycled under zoom) immediately satisfies this.
  `[HACK]` today this is maintained by hand-syncing per-window "sub-layer" at every
  entry point (float-layer.sh called from 4 places, fullscreen.sh, stack-cycle.sh
  raising/dropping tabs). Normatively, layering is *derived* from state (float? zoomed?)
  the same way geometry is derived from the tree — never stored per window.
- **I-5 · Order stability.** Tab order changes only via the operations that say they
  change it (reorder, join, eject, close). Nothing else — not workspace moves, not
  focus, not resize — may permute tabs.
- **I-6 · Operation atomicity.** Every operation is a single transaction from one valid
  state to another. Observers — hover-focus, the tab indicator, the next queued
  operation — never see intermediates.
  `[HACK]` this single rule replaces the largest family of current workarounds:
  suppressing focus-follows-mouse around multi-step scripts (move.sh, move-space.sh,
  kill.sh), capturing window ids "ONCE up front" so focus can't drift mid-script,
  `sleep`-based settling, re-reading "fresh" frames mid-operation, and local
  simulation of swap sequences to avoid racing async tree updates. In a real
  implementation the layout engine applies each operation to its own model
  synchronously and *then* realizes it on screen.
- **I-7 · Focus determinism.** Every operation defines its focus outcome (per §3). An
  operation's focus outcome cannot be pre-empted by hover (consequence of I-6); a real
  pointer *move* after the operation may of course refocus.
- **I-8 · No implicit stacking.** Containers gain tabs only via the explicit paths:
  armed insertion at window birth, or move-into-stack. Plain moves between tiles,
  window births with nothing armed, and drag-drops never create or join a stack.
- **I-9 · Collapse.** A container never has 0 tabs: when the last tab leaves (close,
  eject, move-away), the container dissolves and its tree slot collapses (sibling
  absorbs the space). A container of 1 is a plain tile (renders no tab bar).
- **I-10 · Workspace-local birth.** A new window materializes on the workspace where its
  launch was invoked, full stop.
  `[HACK]` macOS parks new windows of an already-running app on that app's existing
  space; launch.sh polls up to 4s for the new window and warps it home. Consequence
  hack: a window born off-workspace never sees the arm, so armed stacking of browsers
  silently degrades to tiling. Normative rule: birth workspace = invocation workspace,
  and the arm therefore always applies.

---

## 3. Operations

Notation: each operation gives **Pre** (when it applies; otherwise it is a no-op),
**Effect**, and **Focus** (final focus, per I-7). "dir" ranges over {west, south, north,
east}. The *focused container* is the container holding the focused window.

### 3.1 focus(dir)

- **Effect:** none (state other than focus unchanged).
- **Focus:** the geometric neighbour in `dir` of the focused container's frame — i.e.
  navigation is between *containers* (a stack is one stop, entered at its active tab).
  From a stacked tab this *escapes* the stack. No neighbour → no-op.
  `[DECISION — resolved §8.1]` no wraparound; navigation does not cross
  workspace/display boundaries.

### 3.2 cycle(next | prev)

- **Pre:** focused container has N ≥ 2.
- **Effect:** active tab index ±1, wrapping N↔1.
- **Focus:** the new active tab.
- **Zoom interaction:** if the workspace is zoomed, it *stays* zoomed and the new active
  tab is shown zoomed — visually the fullscreen surface persists and content swaps
  beneath it, with no intermediate un-zoomed frame.
  `[HACK]` implemented by never touching zoom (it's a node property that toggling would
  destroy) and juggling per-window sub-layers so the arriving tab draws over the one
  left. Falls out of I-4 automatically in the rebuild.
- **Input note:** cycle fires once per physical keypress; key auto-repeat must not
  multi-fire it (currently guaranteed by routing through Karabiner instead of skhd).

### 3.3 move(dir)   — "move window", the richest operation

Case **A — focused container has N = 1 (plain tile):**

- A1. Neighbour in `dir` is a container with N ≥ 2 → **join**: the window leaves its
  slot (I-9 collapse) and becomes a tab of the neighbour at the **near edge** — the tab
  index adjacent to the side it entered from: moving **west** (entering from the right)
  → index N (rightmost); moving **east** (entering from the left) → index 1 (leftmost).
  `[DECISION — resolved §8.2]` moving north/south into a stack: the window enters as
  the last (rightmost) tab and becomes active (the current system leaves this to
  wherever yabai drops it).
  **Focus:** the moved window, which becomes the active tab.
- A2. Neighbour is a container with N = 1 → **relocate** (i3 move): the window leaves
  its slot and re-inserts as a split-sibling of the neighbour on the near side. Never
  joins/creates a stack (I-8). **Focus:** follows the moved window.
- A3. No neighbour → no-op.
  `[DECISION — resolved §8.3]` stays a no-op (i3 would move to the adjacent output /
  wrap); revisit only if multi-display support is added.

Case **B — focused container has N ≥ 2 (focused window is tab i of N):**

- B1. `dir` = west, i > 1 → **reorder left**: swap tabs i and i−1. Focus unchanged
  (moved window stays focused, now at i−1).
- B2. `dir` = east, i < N → **reorder right**: swap tabs i and i+1.
- B3. `dir` = west at i = 1, or east at i = N, or `dir` ∈ {north, south} → **eject**:
  the window leaves the container (order of the rest preserved, I-5) and re-inserts
  into the tree in direction `dir`:
  - if the container has a tree neighbour in `dir`: relocate onto it as in A1/A2
    (including joining *another* stack if the neighbour is one);
  - if the container is at the edge (no neighbour): the container's tree slot splits —
    the ejected window becomes a new sibling tile on side `dir`, the remaining
    container shifts opposite. (Eject-west from the leftmost tab of a screen-left
    stack ⇒ window tiles on the left, stack on the right.)
  **Focus:** the ejected window.
  `[HACK]` in-place eject is implemented as float → arm insert on a sibling → unfloat;
  normatively it is a plain detach + tree-insert primitive.

**Traversal property** (the design intent behind A1 + B1/B2 + B3, worth preserving as a
test): repeatedly pressing move(east) walks a window from the west: it enters a stack at
index 1, advances one tab position per press, and exits out the east side; symmetric for
west. A window can thus be driven through any row of the layout with one repeated key.

### 3.4 move_to_workspace(n)

- **Pre:** focused window exists, target ≠ current workspace.
- **Effect:**
  - N = 1: the window alone leaves the tree (collapse) and enters workspace n's tree at
    its default insertion point.
  - N ≥ 2: the **entire container** moves: same tab order (I-5), same active tab. It
    enters workspace n's tree as one container.
- **Focus:** does **not** follow (i3 "move container to workspace"). Focus stays on the
  origin workspace, landing on the next-picked container there; the move is visually
  silent on the origin beyond the departure. The moved container's active tab is
  preserved so navigating to n later shows the same tab.
  `[DECISION — resolved §8.4]` the origin re-focuses the neighbour that absorbed the
  freed space (currently "whatever yabai picks").
  `[HACK]` the whole operation is currently: relocate each member individually, re-stack
  onto an anchor, then selection-sort the tab order back with id-addressed swaps, with
  FFM suppressed throughout and an in-memory simulation to dodge async-tree races.
  Normatively it is *one* transaction: detach subtree, attach subtree.

### 3.5 arm(kind) / disarm   — insertion directive

- `arm(split-h)` / `arm(split-v)`: the next window born on the focused workspace splits
  the *armed target* horizontally / vertically instead of using default placement.
- `arm(stack)`: the next window born on the focused workspace joins the armed target's
  container as a new tab.
- Arm is a **toggle** per kind: arming the same kind again disarms; arming a different
  kind replaces. Arm targets the window focused at arm time. The armed target shows a
  visible cue (currently: translucent accent overlay).
- **Consumption:** exactly one birth consumes the arm; it then clears. Disarm also
  clears. `[DECISION — resolved §8.5]` additionally, the arm expires when the armed
  target window loses focus (unconsumed arms currently persist indefinitely). The cue
  disappears with it.

### 3.6 new_window(app, launchArgs)

- **Effect:** a window is born on the current workspace (I-10). Then:
  - arm pending on this workspace → consume it: enter as directed (stack → new tab in
    the target container; split-h/v → split the target). For stack entry:
    `[DECISION — resolved §8.6]` **appended as the last (rightmost) tab, and becomes
    active** (yabai's current index is unspecified). Same end-entry rule as §8.2.
  - no arm, and the window passes tiling admission (R-1) → default placement: split the
    focused container (auto orientation, ratio 0.5, new window = second child). A
    focused *stack* with nothing armed still just gets a BSP sibling — never implicit
    join (I-8).
  - fails admission (R-1) → born floating, centred, above tiles (I-4).
- **Focus:** the new window.

### 3.7 close()

- **Effect:** a *request* to close the focused window, delegated to the app — never a
  force-kill. The app may interpose (unsaved-changes prompt) or refuse; **layout
  mutates only when the window actually dies** (then: tab removed / container
  collapsed per I-9).
- App-boundary policy (normative): closing the last window of an app also quits the
  app, except apps designated *persistent* (e.g. Finder) which only lose the window.
  Editor-like apps get their own confirm flow (current: nvim asked to `:confirm qa`
  over RPC so *it* decides; window closes only once the editor is truly gone).
- **Focus** (when the closed window was tab i of N ≥ 2): the tab that was at i−1, else
  the one at i+1 (i.e. prefer the left neighbour tab). If N was 2 the survivor is now a
  plain tile and receives focus. If the container dissolved: `[DECISION — resolved
  §8.4]` focus goes to the container that absorbs the freed space.
  `[HACK]` successor capture before close + FFM suppression + a bounded poll for the
  window to disappear + explicit refocus — all replaced by I-6/I-7 plus a real
  window-destroyed event.

### 3.8 float_toggle()

- tiled → floating: leaves the tree (collapse per I-9 — note: if it was a tab, only
  that tab leaves), **resized to a centred medium box** (v0.3 build: 62% × 72% of the
  work area) and raised above the tiles per I-4. It must NOT keep its column frame —
  that just covers the other stack. Windows that float automatically (Finder, System Settings…) get the SAME centred
  box, so every floating window on the system is one consistent size; an app that
  refuses the size is centred at whatever size it insisted on.
- floating → tiled: re-enters the current workspace's tree at default placement (as a
  birth without arm), subject to admission R-1. `[DECISION — resolved §8.8]` default
  birth slot; no remembered position.
- **Focus:** the toggled window.

### 3.9 fullscreen_toggle()   (zoom)

- Toggles `zoomed` on the focused workspace (requires a tiled focused window). Zoomed:
  every tab of every container at the full area; the focused container's active tab on
  top, above floats (I-4); tree position and all split ratios untouched. Focus
  west/east switches containers by raising, never resizing. Only the focused
  container's strip is drawn, at the full width. Unzoom restores derived geometry. A
  workspace left with no tiled windows drops its zoom. Cycling while zoomed: see 3.2.

### 3.10 resize(edge, delta) — in resize mode

- **Mode:** `resize` mode is entered/exited explicitly (enter: $mod+r; exit: r /
  Return / Esc). Within the mode, steps are `edge ∈ {right, bottom}`, `delta = ±40px`.
- **Effect:** adjusts the ratio of the split whose boundary is the focused container's
  `edge` (falling back to the opposite edge at layout borders, i.e. standard BSP edge
  resize). **Clamped by I-3:** a step that would push any container below its content
  minimum (including growing a *neighbour* into a stack) is reduced to the largest
  legal step (current behaviour: rejected entirely).
  `[HACK]` min sizes are unknowable in yabai, so the current script counts "broken
  stacks" (same-origin tabs with diverging sizes) before/after the step and reverts on
  regression — empirical, per-keypress. Normative: the layout engine knows/queries
  min-size and clamps a priori.
- **balance():** set every split ratio on the workspace to 0.5 (available in default
  mode and resize mode).

### 3.11 toggle_split_orientation()

- Flips the orientation (H↔V) of the split above the focused container.

### 3.12 workspace_focus(n)

- Visible workspace := n. Focus := n's remembered focus (its most recently focused
  container's active tab).

### 3.13 Pointer operations

- With the pointer modifier held (currently plain Cmd): drag = move; the drop action on
  another tile is **swap** (the two windows exchange tree slots — deliberately not
  drop-to-stack, I-8). Right-drag = resize (subject to I-3 like keyboard resize).
- Hover-to-focus and focus-to-pointer warp per §1.3.

### 3.14 Tiling admission `R-1` (rule, not keybound)

A window is managed as a tile only if it can conform to arbitrary container geometry:

- **Above the normal window-server layer → not managed at all.** Not tiled, not floated,
  not centred, not moved: `kCGWindowLayer != 0` is the window server already saying this
  thing floats over everything, which is what a picture-in-picture window, a HUD panel or a
  system overlay is. Nothing in AX says so — measured 2026-09-04, Chrome's document-PiP
  window (the one Zoom on the web opens when you leave its tab) reports subrole
  `AXStandardWindow` with a settable size, indistinguishable from a document window, and was
  being tiled into a half-screen column. Its layer is 3. A PiP opens at the size the app
  chose and keeps it.
  The two exceptions, both of them a window we are already holding wrongly: evicting one
  that an earlier build had tiled (it is sitting at a column's size, so "leave it alone" is
  not an option) and an explicit `float_toggle` on one. Both put it in a small 16:9 box in
  the **top-right corner** — the rule for anything we are forced to place.
- **AX subrole other than `AXStandardWindow` → not managed at all**, same as the layer
  rule: menus, dropdowns, popovers, tooltips and dialogs are placed by the app next to
  whatever opened them. Floating them centred and resized every Ableton dropdown to a
  62% × 72% box mid-screen (fixed 2026-09-24).
- `resizable = false` → float (+centre, I-4).
- `minSize` known and larger than a "reasonable smallest tile" (currently: a
  half-display box, the footprint at 3 tiles up) → float + centre.
- Explicit always-float set (in code: System Settings, System Information, Finder,
  Calculator, IINA — Finder additionally pinned to a stock 900×560 because it
  remembers ballooned sizes). IINA is there because a video window is furniture, not a
  pane: AX reports it resizable, so without the entry it tiles and a 300×72 player gets
  stretched to fill a column. NB this list named Parrot before 2026-09-06 but the code
  never contained it — unresolved, not a deliberate removal.
- A floated-at-birth window that later un-floats is re-admitted through the same rule.
  `[HACK]` minSize is unobservable today, so class 2 is detected *after the fact*: tile
  it, wait 100ms, check whether the settled frame overlaps a neighbour or spills
  off-display (counting only windows that really occupy screen space — visible, with a
  live accessibility reference — because stale phantom entries once floated everything).
  Errs toward not-floating. Normative: query min size; the overlap oracle dies.

### 3.15 De-minimize / restore

- A window returning from minimized/hidden resumes its prior role (tab of its
  container / float), and layering is re-derived (I-4).

---

## 4. Presentation rules

- **P-1 · Tab indicator.** A container with N ≥ 2 shows a tab strip in the gap directly
  above its frame: the width (inset ~10px past each rounded corner) divided into N
  equal slots, left→right = tab order; the **active** tab's slot is painted as a thin
  (3px) accent-coloured segment. N < 2 → no strip. The strip is click-through, follows
  workspace visibility (only the visible workspace's stacks paint), and sits above
  tiles but below system chrome.
  `[DECISION — resolved §8.7]` **active-only**, as the old rice did: only the active
  tab's segment is painted; inactive tabs are inferred from the gaps. Full strip and
  titles were considered and rejected for v1.
  **No strip on a native-fullscreen app's space** (added 2026-09-04): such a space is
  macOS's own — one window, no columns, nothing the bar could say. The WM does not
  adopt, admit or draw there at all. Not to be confused with §3.9 zoom, which is the
  WM's own and deliberately *keeps* the focused container's strip so cycling tabs while
  zoomed still reads.
- **P-2 · Arm cue.** The armed target renders a visible insertion cue (currently
  yabai's insert-feedback overlay at 50% accent).
- **P-3 · Focus cue.** A thin accent border on the focused window (currently disabled
  but wired — JankyBorders).
- **P-4 · Event-driven rendering.** All presentation reacts to state
  change events; zero polling, zero work at rest. (The indicator is currently poked by
  10 WM signals, debounced 40ms, diff-guarded. In a rebuild where the WM *is* the
  renderer, this is free.)
- **P-5 · Instant motion.** Window operations render without animation (today: system
  animation times zeroed, reduce-motion on).

---

## 5. Recorded keybindings (current, to be repurposed)

> **Rebuild note (2026-08-30): `$mod` was left open here.** The build settled on Caps
> Lock held, remapped to F18 with `hidutil`, with Ctrl+Opt+Cmd as a fallback (see
> README). The table below records the OLD bindings for reference only.

`$mod` = Caps Lock remapped to Hyper (⌘⌃⌥); one physical key. skhd binds
`cmd + ctrl + alt` combos; stack-arm and stack-cycle route through Karabiner instead of
skhd solely for single-fire / stateful-toggle reasons `[HACK]`. `[DECISION — resolved
§8.9]` the new WM owns all WM bindings and modal input; Karabiner (if reinstalled at
all post-teardown) keeps only the Caps Lock → Hyper source remap and non-WM remapping.

| Key | Operation |
|---|---|
| $mod+←↓↑→ | focus(dir) |
| $mod+Shift+←↓↑→ | move(dir) |
| Hyper+Tab / Hyper+Shift+Tab | cycle(next / prev) |
| $mod+1..0 | workspace_focus — UNBOUND 2026-09-03: macOS's Ctrl+arrows does this |
| $mod+Shift+1..0 | move_to_workspace — UNBOUND 2026-09-14: CGSMoveWindowsToManagedSpace desynced layout and window server; swallowed |
| $mod+s | arm(stack) toggle |
| $mod+w | arm(stack) raw toggle (native) |
| $mod+h / $mod+v | arm(split-h) / arm(split-v) |
| $mod+e | toggle_split_orientation |
| $mod+f | fullscreen_toggle (zoom) |
| $mod+Shift+space | float_toggle |
| $mod+space | balance |
| $mod+r | enter resize mode |
| resize: j / ; (or ←/→) | resize width −40 / +40 |
| resize: k / l (or ↓/↑) | resize height +40 / −40 |
| resize: space | balance |
| resize: r / Return / Esc | exit resize mode |
| $mod+Shift+q | close — UNBOUND 2026-09-03: Cmd+W (and Cmd+Q) already do this natively. The WM still owns where focus lands afterwards (3.7). |
| $mod+Return | new_window(terminal) |
| $mod+i | new_window(VS Code) |
| $mod+o | new_window(browser) |
| $mod+Shift+z | open Finder |
| $mod+Shift+c / $mod+Shift+r | reload/restart WM |
| $mod+Esc | Force Quit dialog (OS) |
| $mod+p | screenshot (OS Cmd+Shift+4) |
| Cmd+drag / Cmd+right-drag | pointer move (drop=swap) / resize |

Non-WM bindings ($mod+Esc, $mod+p, launchers' specific apps) are environment, not part
of the abstract machine, but recorded for completeness.

---

## 6. Parameters (current values)

| Parameter | Value |
|---|---|
| Gaps / outer padding | 8px / 8px |
| Default split ratio | 0.5 |
| Split orientation | auto (longer side) |
| New-window placement | second child |
| Resize step | 40px |
| Float toggle size | centred, grid 8:8:1:1:6:6 (~¾ box) |
| Finder float size | 900×560 pinned |
| Tab strip | 3px thick, 1px slot inset, 10px corner inset |
| Accent | single source of truth (`theme.sh`, currently #ffffff) |
| Admission slack | 20px tolerance on overlap/spill `[HACK — dies with the oracle]` |

---

## 7. Hack register — summary of what the rebuild deletes

Each hack below is *replaced by* the cited normative rule; none of them are features.

| # | Current hack | Replaced by |
|---|---|---|
| H1 | FFM suppress/restore around move, move-space, close (incl. "restore known-good, never read-back" because yabai reports off as `disabled`) | I-6 atomicity, I-7 focus determinism |
| H2 | Wake/unlock watcher re-arming focus-follows-mouse (macOS tears down the event tap; yabai never re-applies) | implementation robustness requirement: input hooks survive sleep/lock or self-heal |
| H3 | Eject via float → arm sibling → unfloat | a real detach/insert tree primitive (3.3 B3) |
| H4 | `--stack` lands at unspecified index → post-hoc swap-walk to the near edge (move.sh) and full selection-sort rebuild (move-space.sh) | defined insertion indices (3.3 A1, 3.6) and container-moves-as-one (3.4) |
| H5 | Karabiner `stack_armed` mirror + blind force-arm/disarm sequences | observable arm state (§1.1) |
| H6 | Empirical broken-stack detect-and-revert in resize | I-3 min-size clamping (3.10) |
| H7 | Post-hoc overlap/spill oracle for un-tileable windows (+100ms settle, phantom-window filters) | R-1 with queryable min size (3.14) |
| H8 | Per-window sub-layer juggling (float-layer.sh at 4 entry points; fullscreen raise/drop; cycle-under-zoom raise/drop) | I-4 derived layering |
| H9 | launch.sh 100ms×40 poll for the new window + warp home from foreign space | I-10 workspace-local birth |
| H10 | Per-app close branches (Ghostty by-id because name-resolution quits the wrong process; Finder never-quit; nvim RPC) | 3.7's app-cooperative close contract; Finder-style persistence stays as *policy*, not branch spaghetti |
| H11 | Stack membership computed by frame-equality matching (`.frame == $f`) everywhere | containers are first-class; membership is structural |
| H12 | Cycle routed through Karabiner to dodge skhd auto-repeat | input layer requirement: single-fire semantics per physical press (3.2) |
| H13 | Hidden `stack-index 0` twin windows parked at the stack frame inflating N | dies with H11 |
| H14 | External indicator process poked by 10 signals + debounce | P-4; renderer owns state |

Also inherited-from-macOS deps worth noting for the rebuild's feasibility study: the
current system needs SIP partially disabled + a boot-arg for space control and layering;
a rebuild should state explicitly which capabilities it needs and from where.

---

## 8. Decision index — RESOLVED 2026-08-30

All nine decisions are settled; the inline `[DECISION]` markers in §§3, 5 and P-1
carry the same resolutions.

**Weight of these resolutions — read this before designing.** This spec is a
*behavioural intent* document, deliberately written above the platform (see
PLATFORM.md for what macOS actually permits). The §8 answers are **defaults for
spots where the old system's behaviour was accidental** — they are the tie-breakers,
not the contract. If the platform makes one awkward or impossible, the design phase
should deviate and record the deviation here, not contort the implementation to
honour a preference. The same spirit applies to the whole spec, in descending order
of rigidity: the §2 invariants are the model's core (bend only with a written
trade-off); the §3 operations describe intent, not mechanism; §6 parameters and §8
defaults are freely revisable. Nothing in this document outranks "it has to actually
work well on macOS".

1. focus(dir): **no wraparound; single display; does not cross workspaces** (3.1).
2. move north/south into a stack: **enters as the last (rightmost) tab, index N, and
   becomes active** (3.3 A1). Together with §8.6: every stack entry that isn't a
   directional near-edge join lands at the end.
3. move(dir) at layout edge for a lone tile: **no-op** (3.3 A3); revisit only if
   multi-display support is added.
4. Origin refocus after move_to_workspace / container dissolve on close: **the
   neighbour that absorbed the freed space** (3.4, 3.7).
5. Arm lifetime: **the arm expires when the armed target window loses focus**
   (3.5); consumed-by-birth and explicit disarm clear it as before.
6. Armed-stack birth index: **appended as the last (rightmost) tab; becomes active**
   (3.6). Same end-entry rule as §8.2.
7. Tab indicator: **full strip** (revised 2026-08-30 during live testing — the
   original active-only choice made a stack invisible in practice): every tab gets
   a segment at the top of its column, the active one bright, the rest dim, so
   count and position read at a glance (P-1). No titles in v1.
8. Un-float / re-admission placement: **default birth slot** (3.8); no remembered
   position.
9. Input-layer boundary: **the WM owns all WM bindings and modal input** (observable
   arm state, single-fire-per-physical-press, resize mode). Karabiner — if
   reinstalled at all post-teardown — keeps only the Caps Lock → Hyper source remap
   and non-WM remapping (§5). H5/H12 are thereby structurally impossible, not just
   deleted. Binding-level detail is design-phase work; the boundary is settled.

---

*Source of truth for the old behaviour: the yabai, skhd, Hammerspoon and Karabiner
configs as read 2026-08-30 (not included here).*
