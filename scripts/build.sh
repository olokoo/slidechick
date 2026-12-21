#!/bin/zsh
# The everyday build: makes build/SlideChick.app.
#
# macOS ties the Accessibility and Screen Recording grants to the app's signature, so
# sign with the same certificate every time or you will be asked again after each build.
# Put yours in scripts/local.env (not committed):
#     SIGN_ID="Apple Development: Your Name (TEAMID)"
# Without one the app is signed ad hoc, which works but loses its grants on every build.
set -e
cd "$(dirname "$0")/.."
[[ -f scripts/local.env ]] && source scripts/local.env

swift build -c release
APP=build/SlideChick.app
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/SlideChick "$APP/Contents/MacOS/SlideChick"
cp Info.plist "$APP/Contents/Info.plist"
# The icon is drawn by Tools/make-icon.swift; redraw it only when that changes.
if [[ ! -f Resources/AppIcon.icns || Tools/make-icon.swift -nt Resources/AppIcon.icns ]]; then
  swift Tools/make-icon.swift Resources
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
scripts/embed-sparkle.sh "$APP" "$(swift build -c release --show-bin-path)" "${SIGN_ID:--}"
codesign --force --sign "${SIGN_ID:--}" --identifier com.olokoo.slidechick "$APP"
echo "built $APP"
