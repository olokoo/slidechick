#!/bin/zsh
# Copies Sparkle.framework into an app bundle and signs its parts, innermost first,
# the way Sparkle's documentation asks for when building outside Xcode.
#
#   scripts/embed-sparkle.sh <SlideChick.app> <swift build bin dir> <signing identity> [release]
#
# "release" adds the hardened runtime and a secure timestamp, which notarisation needs.
# The XPC services are left out: they are only needed by sandboxed apps, and
# SlideChick is not sandboxed (it could not move other apps' windows if it were).
set -e
APP="$1" BIN="$2" IDENTITY="$3" MODE="${4:-}"
SRC="$BIN/Sparkle.framework"
FW="$APP/Contents/Frameworks/Sparkle.framework"
[[ -d "$SRC" ]] || { echo "No Sparkle.framework in $BIN; did swift build run?" >&2; exit 1; }

mkdir -p "$APP/Contents/Frameworks"
rm -rf "$FW"
ditto "$SRC" "$FW"  # keeps the framework's symlinks intact
rm -rf "$FW/Versions/B/XPCServices" "$FW/XPCServices"

FLAGS=(--force --sign "$IDENTITY")
[[ "$MODE" == release ]] && FLAGS+=(--options runtime --timestamp)
codesign "${FLAGS[@]}" "$FW/Versions/B/Autoupdate"
codesign "${FLAGS[@]}" "$FW/Versions/B/Updater.app"
codesign "${FLAGS[@]}" "$FW"
