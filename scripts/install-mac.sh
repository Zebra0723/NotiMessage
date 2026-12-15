#!/bin/bash
# Installs or updates Crew from the latest GitHub release.
# Your chats, agents and settings are kept: they live in ~/Library/Application Support/Crew.
set -euo pipefail

if [ "$(uname -m)" != "arm64" ]; then
  echo "Crew is built for Apple silicon Macs (M1 and later)." >&2
  exit 1
fi
if [ "$(sw_vers -productVersion | cut -d. -f1)" -lt 26 ]; then
  echo "Crew needs macOS 26 (Tahoe) or later. This Mac has macOS $(sw_vers -productVersion)." >&2
  exit 1
fi

URL="https://github.com/Zebra0723/AIFriend/releases/download/latest/Crew-mac.zip"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "Quitting Crew if it is open..."
osascript -e 'quit app "Crew"' >/dev/null 2>&1 || true
sleep 2
pkill -x Crew >/dev/null 2>&1 || true

echo "Downloading Crew..."
curl -fL --progress-bar -o "$TMP/Crew.zip" "$URL"

echo "Installing..."
ditto -x -k "$TMP/Crew.zip" "$TMP/unzipped"
rm -rf /Applications/Crew.app
ditto "$TMP/unzipped/Crew.app" /Applications/Crew.app
xattr -cr /Applications/Crew.app

VERSION="$(defaults read /Applications/Crew.app/Contents/Info.plist CFBundleShortVersionString 2>/dev/null || echo unknown)"
echo "Done. Installed Crew version $VERSION. Opening it now."
open /Applications/Crew.app
