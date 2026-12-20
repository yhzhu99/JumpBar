#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT_DIR/scripts/build-mac.sh"

TARGET="/Applications/JumpBar.app"
echo "Installing to $TARGET..."

# Gracefully terminate any running instance before replacing the app bundle
osascript -e 'tell application "JumpBar" to quit' >/dev/null 2>&1 || true
sleep 0.3

rm -rf "$TARGET"
cp -R "$ROOT_DIR/dist/JumpBar.app" "$TARGET"
echo "Installed $TARGET"
echo "Launch with: open /Applications/JumpBar.app"
