#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="$HOME/.local/bin"
SHARE_DIR="$HOME/.local/share/nuc8-alc235-fix"
AGENT_DIR="$HOME/Library/LaunchAgents"
LOG_DIR="$HOME/Library/Logs"
PLIST_PATH="$AGENT_DIR/com.local.nuc8-alc235-fix.plist"
LABEL="com.local.nuc8-alc235-fix"

echo "==> Checking swiftc..."
if ! command -v swiftc >/dev/null 2>&1; then
  echo "Error: swiftc not found. Please install Xcode Command Line Tools via: xcode-select --install" >&2
  exit 1
fi

echo "==> Checking AppleALC ALCUserClientProvider (alcverbs=1)..."
if ! ioreg -rc ALCUserClientProvider 2>/dev/null | grep -q "ReadyForALCVerbs"; then
  echo "Warning: ReadyForALCVerbs not detected in IORegistry."
  echo "Make sure 'alcverbs=1' is in OpenCore boot-args (or alc-verbs=<01000000> in DeviceProperties) and reboot."
fi

mkdir -p "$BIN_DIR" "$SHARE_DIR" "$AGENT_DIR" "$LOG_DIR"

echo "==> Installing source and compiling $BIN_DIR/nuc8-alc235-fix..."
cp "$SCRIPT_DIR/src/main.swift" "$SHARE_DIR/main.swift"
swiftc -O -framework AppKit -framework CoreAudio -framework IOKit \
  "$SHARE_DIR/main.swift" \
  -o "$BIN_DIR/nuc8-alc235-fix"

echo "==> Writing LaunchAgent: $PLIST_PATH"
cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>${LABEL}</string>
	<key>ProgramArguments</key>
	<array>
		<string>${BIN_DIR}/nuc8-alc235-fix</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>StandardOutPath</key>
	<string>${LOG_DIR}/nuc8-alc235-fix.log</string>
	<key>StandardErrorPath</key>
	<string>${LOG_DIR}/nuc8-alc235-fix.log</string>
</dict>
</plist>
EOF

plutil -lint "$PLIST_PATH"

echo "==> Starting LaunchAgent..."
launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH"

sleep 1
echo "==> Verifying live ALC235 register status:"
"$BIN_DIR/nuc8-alc235-fix" --status
echo "==> Done! Log file: $LOG_DIR/nuc8-alc235-fix.log"
