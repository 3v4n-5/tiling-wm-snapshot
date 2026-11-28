#!/bin/bash
# install.sh — build, sign, install and start tiling-wm for the current user.
# Run it again after any change to rebuild and restart the agent.
#
# Why the signing: macOS keys the Accessibility grant to the code-signing identity.
# Signing every build with the same local certificate, under a designated requirement
# of identifier + certificate name, keeps the grant across rebuilds and reboots. An
# unsigned or ad-hoc build is keyed by its hash and loses the grant on every rebuild.
set -euo pipefail
cd "$(dirname "$0")"

ID="local.tiling-wm"                 # signing identifier and launchd label
CERT="tiling-wm-dev"                 # self-signed code-signing certificate
BIN="$HOME/.local/bin"
DEPLOY="$BIN/tiling-wm"
HOST="$BIN/twm-chrome-host"
PLIST="$HOME/Library/LaunchAgents/$ID.plist"
CHROME_HOSTS="$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts"
EXT_ID="pnlbkhfgognmolbdknefinenjpoeccll"   # fixed by the "key" in chrome/manifest.json
REQ="identifier \"$ID\" and certificate leaf[subject.CN] = \"$CERT\""

swift run -c release twm-tests       # never install a build whose core tests fail
swift build -c release

# ---- signing certificate -------------------------------------------------------
if ! security find-identity -p codesigning | grep -q "\"$CERT\""; then
  echo "install.sh: creating self-signed code-signing certificate \"$CERT\" in the login keychain"
  T="$(mktemp -d)"
  trap 'rm -rf "$T"' EXIT
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$CERT" \
    -addext "basicConstraints=critical,CA:false" \
    -addext "keyUsage=critical,digitalSignature" \
    -addext "extendedKeyUsage=critical,codeSigning" \
    -keyout "$T/key.pem" -out "$T/cert.pem" 2>/dev/null
  /usr/bin/openssl pkcs12 -export -inkey "$T/key.pem" -in "$T/cert.pem" \
    -out "$T/id.p12" -passout pass:tiling-wm
  security import "$T/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" \
    -P tiling-wm -T /usr/bin/codesign >/dev/null
fi

# ---- binaries ------------------------------------------------------------------
# The grant is also keyed to the path the kernel resolves, so install to a real
# directory: if ~/.local/bin is a symlink, changing that link later drops the grant.
mkdir -p "$BIN"
REAL="$(cd "$BIN" && pwd -P)/tiling-wm"
if [ "$REAL" != "$DEPLOY" ] || [ -L "$DEPLOY" ]; then
  echo "install.sh: $DEPLOY resolves to $REAL. Make $BIN a real directory first." >&2
  exit 1
fi
cp .build/release/tiling-wm "$DEPLOY.new"
codesign -f -s "$CERT" --identifier "$ID" -r="designated => $REQ" "$DEPLOY.new"
codesign --verify --strict -R="$REQ" "$DEPLOY.new"
# A rename, not an overwrite: the running agent keeps its old file and is not killed
# for an invalid signature mid-copy.
mv -f "$DEPLOY.new" "$DEPLOY"
cp .build/release/twm-chrome-host "$HOST.new" && mv -f "$HOST.new" "$HOST"

# ---- Chrome native-messaging host (used only with the extension in chrome/) ------
mkdir -p "$CHROME_HOSTS"
cat > "$CHROME_HOSTS/local.tiling_wm.json" <<EOF
{
  "name": "local.tiling_wm",
  "description": "tiling-wm window placement",
  "path": "$HOST",
  "type": "stdio",
  "allowed_origins": ["chrome-extension://$EXT_ID/"]
}
EOF

# ---- launchd agent -------------------------------------------------------------
mkdir -p "$(dirname "$PLIST")"
NEW_PLIST="$(cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$ID</string>
	<key>ProgramArguments</key>
	<array>
		<string>$DEPLOY</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>ProcessType</key>
	<string>Interactive</string>
	<key>StandardErrorPath</key>
	<string>$HOME/Library/Logs/tiling-wm.err</string>
</dict>
</plist>
EOF
)"
DOMAIN="gui/$(id -u)"
if [ ! -f "$PLIST" ] || [ "$(cat "$PLIST")" != "$NEW_PLIST" ]; then
  launchctl bootout "$DOMAIN/$ID" 2>/dev/null || true
  printf '%s\n' "$NEW_PLIST" > "$PLIST"
fi
if launchctl print "$DOMAIN/$ID" >/dev/null 2>&1; then
  launchctl kickstart -k "$DOMAIN/$ID"
else
  launchctl bootstrap "$DOMAIN" "$PLIST"
fi

sleep 1
echo
echo "install.sh: installed $DEPLOY and started $ID."
echo "Log: ~/Library/Logs/tiling-wm.log"
tail -n 3 "$HOME/Library/Logs/tiling-wm.log" 2>/dev/null || true
