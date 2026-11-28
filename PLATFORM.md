# Platform constraints — what macOS actually permits

Companion to `SPEC.md`. The spec is the abstract machine: what the system should *do*,
stated independently of any platform. This document is the other half — what macOS will
*let* a userland process do, which APIs provide each capability, and what each one costs.

§7 of the spec closes by asking for exactly this: *"a rebuild should state explicitly
which capabilities it needs and from where."* This is that register.

Nothing here is normative about behaviour. Where a platform limit forces a behavioural
choice, it is flagged and pointed at the relevant `[DECISION]` in §8 rather than decided
here.

Findings dated 2026-08-30, from the design conversation preceding the spec.

---

## 1. The rejected architecture: a wrapper window

The original idea was an application that *visually hosts* other macOS apps inside its
own window — a proxy window manager, sidestepping rounded corners and positioning hacks
by owning the frame everything is drawn into.

**This is not possible on macOS.** It is worth recording why, because the idea is
intuitive and will otherwise resurface:

- There is **no cross-process window reparenting**. macOS has no equivalent to Windows'
  `SetParent()`. WindowServer enforces window ownership per-process and exposes no public
  API to adopt another application's windows — this is the basis of X11 tiling WMs and it
  simply has no counterpart here.
- The only way to *display* another process's window inside yours is to capture it
  (ScreenCaptureKit / IOSurface sharing) and composite the frames yourself. That is
  compositing, not embedding.
- Compositing forces you to synthesise and forward every keystroke, click, scroll and IME
  event back to the real window, with a frame of latency on all of it. Accessibility,
  drag-and-drop and text input all break. The result is a VNC client to your own machine —
  strictly worse than the current rice.

**Consequence for the spec:** the WM positions real windows; it never contains them. The
presentation rules in §4 — including the tab strip (P-1) — must be drawn as *overlay*
windows the WM owns, floating above windows it does not own.

## 2. The substrate that works: the Accessibility API

The viable architecture is a launcher/positioner driving `AXUIElement`:

| Need | Mechanism |
|---|---|
| Enumerate windows | `AXUIElement` per-application, `AXWindows` |
| Read/write geometry | `AXPosition`, `AXSize` |
| Raise / focus | `AXRaise`, `AXFocusedWindow`, `AXMain` |
| Observe window lifecycle | `AXObserver` notifications (created, destroyed, moved, resized) |
| Launch applications | `NSWorkspace` |

Cost: **one Accessibility permission grant**, once, in System Settings. **No SIP changes,
nothing injected into any Apple process.** That is the entire difference from yabai, and
it is the point of the rebuild — the old setup ran with SIP filesystem protections
disabled solely to support the scripting addition.

## 3. Apple's built-in tiling is not a foundation

Sequoia's window tiling is a **user-facing feature with no public API**. There is nothing
to call, extend, hook or subclass. A WM does not build *on* it — it reimplements alongside
it, and Sequoia's tiling will actively fight programmatic positioning by reflowing windows
the WM has placed.

**Recommendation:** the rebuild assumes Sequoia tiling is disabled, and says so in its
setup requirements. Most macOS WMs tell users the same.

## 4. Workspaces: native Spaces are scriptable without SIP

This is the finding that changed the plan. An earlier draft wrongly claimed that Spaces
require SIP.

**Spaces can be created, removed and switched from a normal process with SIP intact.**
Hammerspoon's `hs.spaces` does it today. The mechanism is not Dock injection — it drives
Mission Control through the **Accessibility API on Dock.app**, plus some private
`CGSSpace` calls that work from an unprivileged process. yabai needs SIP disabled because
it takes the *other* route: injecting a scripting addition into Dock.

So the landscape is three approaches, not two:

| | Spaces | SIP | Trade |
|---|---|---|---|
| **yabai** | Native, deep | **Disabled** | Most capable, least stable — the current pain |
| **AeroSpace** | Fake (windows parked off-screen) | Untouched | Rock solid, but Mission Control, SketchyBar and the OS don't see them as Spaces |
| **Hammerspoon-style** | **Native** | **Untouched** | Works today; private APIs + AX-driven Mission Control are slower and can break on OS updates |

The third row is the target. Its risk is honest and should be carried explicitly: private
`CGSSpace` calls are unsupported and may break on any macOS release, so workspace control
must sit behind a single narrow interface that can be swapped for the AeroSpace-style
off-screen fallback without touching the rest of the system.

**Bearing on the spec:** §3.4 `move_to_workspace(n)`, §3.12 `workspace_focus(n)` and
invariant I-10 (workspace-local birth) all depend on this layer. H9's 100ms×40 poll and
warp-home exists because yabai's space handling is asynchronous; a native implementation
must still treat Space switching as *asynchronous with an observable completion*, not as a
synchronous call.

## 5. Tabs are the hard part

Native macOS tabs (`NSWindow` tabbing) only work **within a single application that opts
in**. There is no mechanism to tab Ghostty together with Safari. A cross-application
stack, which is what §1.1's container model requires, means:

- stacking real windows at identical frames, with only the active one raised (§I-4 derived
  layering), and
- **drawing the tab strip yourself** in a borderless, non-activating overlay window the WM
  owns.

This is where P-1's open question (active-only indicator vs. full strip, titles in slots —
§8 DECISION 7) becomes a build-cost question as well as a design one: a full strip means
the overlay must track titles and per-window state live, an active-only indicator does not.

## 6. Known friction

Two things bite every macOS WM and should be assumed, not discovered:

- **Poor AX citizens.** Electron apps in particular misreport geometry, ignore or delay
  `AXSize` writes, and sometimes fail to emit `AXObserver` notifications. This is the real
  source of the "settle" delays in the current rice (H7's +100ms). The rebuild replaces the
  post-hoc oracle with R-1 admission (§3.14), but R-1 needs a *queryable* min size — and
  for these apps the query itself is unreliable. Expect a per-app quirks table; keep it
  data, not the branch spaghetti H10 records.
- **Window move animations.** macOS animates window frame changes and this cannot be fully
  suppressed from userland. It is the visible jank people complain about in AX-based WMs.
  Worth measuring early — it bears directly on whether the whole approach feels acceptable.

## 7. Bearing on the open decisions

- **DECISION 9 (input-layer boundary vs. Karabiner)** is the one most entangled with this
  document. The recommendation there — WM owns all WM bindings and modal input, Karabiner
  keeps only the Hyper source remap — presumes the WM runs as its own long-lived process
  with its own event tap and observable arm state. Everything above supports that process
  model, so the recommendation stands on platform grounds as well as design ones.
- **§7's H2** (event tap torn down on wake/unlock) is a platform behaviour, not a yabai
  bug: macOS invalidates event taps across sleep and lock. Any WM owning its own input
  layer must register for wake/unlock notifications and re-arm, or run the tap in a
  watchdogged child. This is a hard requirement on the rebuild, not a robustness nicety.

## 8. Next step — DONE: spike PASSED (2026-08-30)

The spike ran on the post-teardown stock baseline (SIP fully enabled), as a small Swift
CLI rather than Hammerspoon (which the teardown removed) — `spike/spaces.swift`, which
doubles as the repo's first code. Findings:

- **Direct `CGSManagedDisplaySetCurrentSpace` works on Tahoe** from an unprivileged
  process: 2–3ms to the server-side flip, and visually fast. The approach is viable; no AeroSpace-style fallback needed.
- **Mild Dock desync confirmed**: the first trackpad swipe after a programmatic switch
  glitches, then recovers. Design item: nudge Dock state after CGS switches (the
  hs.spaces trick) or accept one rough gesture.
- **Synthesized Ctrl+arrow did not switch** despite trust + enabled shortcuts —
  unresolved; keep as fallback candidate only.
- **Space-change *events* are an open design item**: `activeSpaceDidChangeNotification`
  never reached the bare CLI; the real WM (a proper app) must verify its event source.

With the §8 decisions resolved (spec v0.2) and this spike green, the gate to the design
phase is fully open.

---

## Sources

- [Apple Developer Forums — embedding another process's NSWindow](https://developer.apple.com/forums/thread/680330) — no cross-process reparenting
- [macos_window_utils](https://github.com/Adrian-Samoticha/macos_window_utils.dart) — IOSurface compositing as the only alternative
- [`hs.spaces` documentation](https://commandpost.fcp.cafe/api-references/hammerspoon/hs.spaces/)
- [`libspaces.m`](https://github.com/Hammerspoon/hammerspoon/blob/master/extensions/spaces/libspaces.m) — the no-SIP Spaces implementation
- [yabai — SIP and the scripting addition](https://github.com/asmvik/yabai/wiki)
