#!/bin/bash
# Installs or updates NotiMessage (the Crew app) from the latest GitHub release.
# Your chats, agents and settings are kept: they live in ~/Library/Application Support/Crew.
set -euo pipefail

if [ "$(uname -m)" != "arm64" ]; then
  echo "NotiMessage is built for Apple silicon Macs (M1 and later)." >&2
  exit 1
fi
if [ "$(sw_vers -productVersion | cut -d. -f1)" -lt 26 ]; then
  echo "NotiMessage needs macOS 26 (Tahoe) or later. This Mac has macOS $(sw_vers -productVersion)." >&2
  exit 1
fi

URL="https://github.com/Zebra0723/NotiMessage/releases/download/latest/NotiMessage-mac.zip"
APP="/Applications/NotiMessage.app"
OLD="/Applications/Crew.app" # what the app was called before
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "Quitting NotiMessage if it is open..."
for name in NotiMessage Crew; do osascript -e "quit app \"$name\"" >/dev/null 2>&1 || true; done
sleep 2
pkill -x NotiMessage >/dev/null 2>&1 || true
pkill -x Crew >/dev/null 2>&1 || true

echo "Downloading NotiMessage..."
curl -fL --progress-bar -o "$TMP/app.zip" "$URL"

echo "Installing..."
ditto -x -k "$TMP/app.zip" "$TMP/unzipped"
rm -rf "$APP"
ditto "$TMP/unzipped/NotiMessage.app" "$APP"
xattr -cr "$APP"
# The same app under its old name: replace it rather than keep two copies.
if [ -d "$OLD" ] && [ "$(defaults read "$OLD/Contents/Info" CFBundleIdentifier 2>/dev/null)" = "local.crew.app" ]; then
  rm -rf "$OLD"
  echo "Replaced the old Crew.app (your chats are kept). If it was in your Dock, drag NotiMessage there instead."
fi

VERSION="$(defaults read "$APP/Contents/Info" CFBundleShortVersionString 2>/dev/null || echo unknown)"
echo "Done. Installed NotiMessage version $VERSION. Opening it now."
open "$APP"
