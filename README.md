# tiling-wm

A tiling window manager for macOS: two columns, each a stack of tabs. Swift, built on
the Accessibility API. It needs one Accessibility grant and no SIP changes.

> **This is a snapshot.** It is a one-time copy of a personal project, published so a
> friend could try it. It will probably not be maintained, and issues or pull requests
> may go unanswered.

## What it does

- The first window on a space fills the screen. The second splits it into two columns.
  Further windows join the focused column as tabs.
- A strip at the top of a column shows its tabs: one segment per tab, the active one
  bright. A lone window shows a bar only while its column has focus.
- Only resizable windows tile. System Settings, System Information, Finder, Calculator
  and IINA float. Menus, dialogs, popovers and picture-in-picture windows are left alone.
- Each native Space has its own layout. Spaces of fullscreen apps are not touched.
  Switch Spaces with macOS's own shortcuts (Ctrl+←/→).

## Requirements

- macOS 14 or later. Tested only on macOS 26 (Tahoe) on Apple silicon.
- Xcode Command Line Tools: `xcode-select --install`.
- One display. The WM uses the first screen only.
- macOS's built-in window tiling turned off (System Settings > Desktop & Dock), or it
  will move windows the WM has placed.

## Install

```sh
git clone https://github.com/3v4n-5/tiling-wm-snapshot.git
cd tiling-wm-snapshot
./install.sh
```

`install.sh`:

1. runs the layout tests and builds a release binary;
2. on the first run, creates a self-signed code-signing certificate, `tiling-wm-dev`, in
   your login keychain. macOS may ask for your login password to let `codesign` use it;
   choose Always Allow;
3. signs and installs `tiling-wm` and `twm-chrome-host` to `~/.local/bin`;
4. installs and starts a launchd agent, `local.tiling-wm`, which also starts at login.

Then grant Accessibility: System Settings > Privacy & Security > Accessibility, turn on
`tiling-wm`. macOS prompts for this on first start. The agent restarts itself once the
grant is there.

The certificate exists so the grant survives rebuilds: macOS ties it to the signing
identity, and an unsigned build would lose it every time. Re-run `./install.sh` after
any change to the code.

## Keys

`$mod` is Caps Lock, held. On start the WM remaps Caps Lock to F18 with `hidutil`, so
Caps Lock no longer toggles capitals. The remap lasts until you log out, even if the WM
stops; `uninstall.sh` clears it. Ctrl+Opt+Cmd also works as `$mod`.

| Key | Action |
|---|---|
| `$mod`+← / → | Focus the left / right column |
| `$mod`+↑ / ↓, `$mod`+Tab / Shift+Tab | Cycle tabs in the focused column |
| `$mod`+Shift+← / → | Move the window one step: through its stack, then into the other column |
| `$mod`+Shift+↑ / ↓ | Reorder the window within its stack |
| `$mod`+f | Zoom: both stacks fill the screen; ← / → switches between them |
| `$mod`+Shift+Space | Float or tile the focused window |
| `$mod`+Space | Reset the divider to the middle |
| `$mod`+= / − | Widen / narrow the focused column |
| `$mod`+Return | New Ghostty window |
| `$mod`+i | New VS Code window |
| `$mod`+o | New Chrome window |
| `$mod`+Shift+z | Finder |
| `$mod`+t | Write the WM's state to the log |

Close windows with Cmd+W as usual.

The launched apps are hardcoded. To change them, edit the `case .launch` block in
`Sources/tiling-wm/Manager.swift` and re-run `./install.sh`. The always-float list is
`alwaysFloat` in the same file. Key bindings are in `Sources/tiling-wm/InputTap.swift`.

## Chrome extension (optional)

Without it, `$mod`+o opens Chrome with `open`, and Chrome may put the new window on
another display or in a fullscreen Space. With it, the window opens in place where it
will tile.

To load it: `chrome://extensions` > Developer mode > Load unpacked > choose the
`chrome/` folder. `install.sh` has already registered the native-messaging host it
talks to.

## Logs

`~/Library/Logs/tiling-wm.log`. It records app names, window ids and geometry, not
window titles. It is not rotated.

## Known limits

- One display only.
- Space handling uses private SkyLight calls, which a macOS update can break.
- No config file; everything is set in code.

## Uninstall

```sh
./uninstall.sh
```

It stops the agent and removes the binaries, plist and native-host manifest. It prints
the few things to remove by hand (Accessibility entry, certificate, logs).

## Repository

| Path | Contents |
|---|---|
| `Sources/TWMCore` | Pure layout model, no AppKit. Tests: `swift run twm-tests` |
| `Sources/tiling-wm` | The WM: sensors, input tap, realization, overlay |
| `Sources/twm-chrome-host` | Native-messaging host for the Chrome extension |
| `chrome/` | The Chrome extension |
| `spike/` | The feasibility test for switching native Spaces |
| `SPEC.md`, `PLATFORM.md`, `DESIGN.md` | Design notes written during the build |

`SPEC.md` was written for an earlier tree layout; the banner at its top describes the
switch to two columns, and the code follows the banner. The notes refer to an older
yabai/skhd/Karabiner setup that this WM replaced.

## License

MIT. See `LICENSE`.
