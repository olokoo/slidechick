#!/bin/zsh
# Builds SlideChick.app into ./build and signs it with a stable identity so macOS
# keeps the Accessibility / Screen Recording grants across rebuilds.
set -e
cd "$(dirname "$0")"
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
codesign --force --sign "${SIGN_ID:-08DB29ED457879DDE193C94FBBA766D848642BC4}" \
  --identifier com.olokoo.slidechick "$APP"
echo "built $APP"
