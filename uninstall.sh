#!/usr/bin/env bash
set -euo pipefail

LABEL="com.local.nuc8-alc235-fix"
PLIST_PATH="$HOME/Library/LaunchAgents/${LABEL}.plist"

echo "==> Stopping LaunchAgent..."
launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true

echo "==> Removing installed files..."
rm -rf \
  "$PLIST_PATH" \
  "$HOME/.local/bin/nuc8-alc235-fix" \
  "$HOME/.local/share/nuc8-alc235-fix" \
  "$HOME/Library/Logs/nuc8-alc235-fix.log"

echo "==> Uninstalled cleanly."
