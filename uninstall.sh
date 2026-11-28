#!/bin/bash
# uninstall.sh — stop tiling-wm and remove what install.sh put in place.
set -uo pipefail

ID="local.tiling-wm"
launchctl bootout "gui/$(id -u)/$ID" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/$ID.plist" \
      "$HOME/.local/bin/tiling-wm" \
      "$HOME/.local/bin/twm-chrome-host" \
      "$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts/local.tiling_wm.json" \
      "$HOME/Library/Caches/tiling-wm-prompted"
rm -rf "$HOME/Library/Application Support/tiling-wm"

# Undo the Caps Lock -> F18 remap. This clears every hidutil key mapping for the
# session; logging out clears it too.
hidutil property --set '{"UserKeyMapping":[]}' >/dev/null

cat <<'EOF'
uninstall.sh: tiling-wm stopped and removed.
Left in place, to remove by hand if you want:
  - the "tiling-wm" entry in System Settings > Privacy & Security > Accessibility
  - the "tiling-wm-dev" certificate in Keychain Access (login keychain)
  - the logs, ~/Library/Logs/tiling-wm.log and tiling-wm.err
  - the Chrome extension, if you loaded it
EOF
