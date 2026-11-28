#!/bin/zsh
# Makes a build other people can open: dist/SlideChick-<version>.dmg, signed with a
# Developer ID certificate, notarised by Apple and stapled.
#
#   scripts/release.sh              build, sign, notarise, staple
#   scripts/release.sh --no-notary  build and sign only, to check the packaging
#   scripts/release.sh --publish    also create GitHub release v<version> with the DMG
#                                   attached as SlideChick.dmg, which the website's
#                                   download button links to. Needs the gh CLI, a clean
#                                   working tree, and HEAD pushed.
#
# One-time setup on the Mac that makes releases. Put the answers in scripts/local.env,
# which is not committed:
#
#   1. A "Developer ID Application" certificate for your team, in the keychain
#      (Xcode > Settings > Accounts > Manage Certificates, or developer.apple.com).
#      Name it exactly, so a Mac with several teams never signs with the wrong one:
#        RELEASE_SIGN_ID="Developer ID Application: Your Name (TEAMID)"
#
#   2. A notarisation credential, either of:
#      a. An App Store Connect API key (appstoreconnect.apple.com > Users and Access >
#         Integrations > Team Keys, with the Developer role):
#           NOTARY_KEY=~/.appstoreconnect/private_keys/AuthKey_XXXXXXXXXX.p8
#           NOTARY_KEY_ID=XXXXXXXXXX
#           NOTARY_ISSUER=xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
#      b. An app-specific password stored in the keychain:
#           xcrun notarytool store-credentials slidechick-notary \
#             --apple-id YOU@EXAMPLE.COM --team-id TEAMID --password APP-SPECIFIC-PASSWORD
#           NOTARY_PROFILE=slidechick-notary
set -e
cd "$(dirname "$0")/.."
[[ -f scripts/local.env ]] && source scripts/local.env

NOTARISE=1
PUBLISH=0
for arg in "$@"; do
  case "$arg" in
    --no-notary) NOTARISE=0 ;;
    --publish) PUBLISH=1 ;;
    *) echo "Unknown option: $arg" >&2; exit 1 ;;
  esac
done
if (( PUBLISH && !NOTARISE )); then
  echo "--publish needs a notarised build; drop --no-notary." >&2
  exit 1
fi

IDENTITY="${RELEASE_SIGN_ID:-}"
if [[ -z "$IDENTITY" ]]; then
  echo "Set RELEASE_SIGN_ID in scripts/local.env to the certificate to release with." >&2
  echo "Developer ID certificates on this Mac:" >&2
  security find-identity -v -p codesigning | grep "Developer ID Application" >&2 || echo "  (none)" >&2
  exit 1
fi

# How to reach Apple's notary service.
NOTARY=()
if [[ -n "${NOTARY_KEY:-}" ]]; then
  NOTARY=(--key "${NOTARY_KEY/#\~/$HOME}" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER")
elif [[ -n "${NOTARY_PROFILE:-}" ]]; then
  NOTARY=(--keychain-profile "$NOTARY_PROFILE")
fi
if (( NOTARISE )); then
  if (( ${#NOTARY} == 0 )); then
    echo "No notarisation credential set. See step 2 at the top of this script," >&2
    echo "or run with --no-notary to check the packaging only." >&2
    exit 1
  fi
  if ! xcrun notarytool history "${NOTARY[@]}" >/dev/null 2>&1; then
    echo "Apple did not accept the notarisation credential. Check it in scripts/local.env." >&2
    exit 1
  fi
fi

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Info.plist)
TAG="v$VERSION"

# Check everything publishing needs before spending minutes on a build.
if (( PUBLISH )); then
  if ! command -v gh >/dev/null; then
    echo "--publish needs the GitHub CLI (brew install gh)." >&2
    exit 1
  fi
  if [[ -n "$(git status --porcelain)" ]]; then
    echo "Commit or stash your changes first, so the release matches what's on GitHub." >&2
    exit 1
  fi
  git fetch -q origin
  if ! git merge-base --is-ancestor HEAD "@{u}" 2>/dev/null; then
    echo "Push your commits first, so the release tag points at code that's on GitHub." >&2
    exit 1
  fi
  if gh release view "$TAG" >/dev/null 2>&1; then
    echo "Release $TAG already exists. Bump CFBundleShortVersionString in Info.plist." >&2
    exit 1
  fi
fi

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

echo "==> Signing as $IDENTITY"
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
  xcrun notarytool submit "$DMG" "${NOTARY[@]}" --wait
  xcrun stapler staple "$DMG"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
else
  echo "==> Skipped notarising: this build will be blocked on other Macs"
fi

if (( PUBLISH )); then
  echo "==> Publishing $TAG"
  # Upload under a fixed name so releases/latest/download/SlideChick.dmg always works.
  UPLOAD=$(mktemp -d)
  cp "$DMG" "$UPLOAD/SlideChick.dmg"
  gh release create "$TAG" "$UPLOAD/SlideChick.dmg" \
    --target "$(git rev-parse HEAD)" \
    --title "SlideChick $VERSION" \
    --generate-notes
  rm -rf "$UPLOAD"
fi
echo "done: $DMG"
