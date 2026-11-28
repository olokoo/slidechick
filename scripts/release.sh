#!/bin/zsh
# Makes a build other people can open: dist/SlideChick-<version>.dmg, signed with a
# Developer ID certificate, notarised by Apple and stapled.
#
#   scripts/release.sh              build, sign, notarise, staple
#   scripts/release.sh --no-notary  build and sign only, to check the packaging
#
# One-time setup:
#   1. A "Developer ID Application" certificate in your keychain (Apple Developer account).
#   2. An app-specific password from https://account.apple.com (Sign-In and Security).
#   3. Store it where notarytool can find it:
#        xcrun notarytool store-credentials slidechick-notary \
#          --apple-id YOU@EXAMPLE.COM --team-id TEAMID --password APP-SPECIFIC-PASSWORD
#
# Settings, from the environment or scripts/local.env:
#   RELEASE_SIGN_ID   the certificate to sign with (default: the first Developer ID Application found)
#   NOTARY_PROFILE    the stored credential's name (default: slidechick-notary)
set -e
cd "$(dirname "$0")/.."
[[ -f scripts/local.env ]] && source scripts/local.env

NOTARISE=1
[[ "$1" == "--no-notary" ]] && NOTARISE=0
PROFILE="${NOTARY_PROFILE:-slidechick-notary}"
IDENTITY="${RELEASE_SIGN_ID:-$(security find-identity -v -p codesigning | awk '/Developer ID Application/ {print $2; exit}')}"
if [[ -z "$IDENTITY" ]]; then
  echo "No Developer ID Application certificate found. See the top of this script." >&2
  exit 1
fi
if (( NOTARISE )) && ! xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1; then
  echo "No notarisation credential named '$PROFILE'. See step 3 at the top of this script," >&2
  echo "or run with --no-notary to check the packaging only." >&2
  exit 1
fi

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Info.plist)
OUT=dist
APP="$OUT/SlideChick.app"
DMG="$OUT/SlideChick-$VERSION.dmg"

echo "==> Building $VERSION"
swift build -c release --arch arm64 --arch x86_64
BIN=$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)
rm -rf "$OUT"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/SlideChick" "$APP/Contents/MacOS/SlideChick"
cp Info.plist "$APP/Contents/Info.plist"
[[ -f Resources/AppIcon.icns ]] || swift Tools/make-icon.swift Resources
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

echo "==> Signing"
codesign --force --options runtime --timestamp --sign "$IDENTITY" --identifier com.olokoo.slidechick "$APP"
codesign --verify --strict --verbose=2 "$APP"

echo "==> Packaging"
STAGE=$(mktemp -d)
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "SlideChick" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"
codesign --force --timestamp --sign "$IDENTITY" "$DMG"

if (( NOTARISE )); then
  echo "==> Notarising (this usually takes a few minutes)"
  xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait
  xcrun stapler staple "$DMG"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
else
  echo "==> Skipped notarising: this build will be blocked on other Macs"
fi
echo "done: $DMG"
