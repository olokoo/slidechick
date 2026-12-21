#!/bin/zsh
# Makes a build other people can open: dist/SlideChick-<version>.dmg, signed with a
# Developer ID certificate, notarised by Apple and stapled.
#
#   scripts/release.sh              build, sign, notarise, staple
#   scripts/release.sh --no-notary  build and sign only, to check the packaging
#   scripts/release.sh --publish    also create GitHub release v<version> with the DMG
#                                   attached as SlideChick.dmg, which the website's
#                                   download button links to, then add it to
#                                   site/appcast.xml and push, which is how installed
#                                   copies hear about it (Sparkle). Needs the gh CLI, a
#                                   clean working tree, and HEAD pushed.
#
# Release notes are the subjects of the commits since the last release.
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
#
#   3. The Sparkle update-signing key. Its public half is SUPublicEDKey in Info.plist.
#      Keep the private half in a file only you can read, outside the repo, so
#      releases work over SSH too (the keychain cannot ask for permission there):
#        SPARKLE_KEY_FILE=~/.config/slidechick/sparkle-ed-key
#      Without it the key is read from the login keychain. Keep a backup either way:
#      without that key, copies already installed refuse every future update.
#
# Over SSH, unlock the keychain first so codesign can use the certificate:
#   security unlock-keychain ~/Library/Keychains/login.keychain-db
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
BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" Info.plist)
MIN_OS=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" Info.plist)
TAG="v$VERSION"
SPARKLE_BIN=.build/artifacts/sparkle/Sparkle/bin
SPARKLE_KEY=()
[[ -n "${SPARKLE_KEY_FILE:-}" ]] && SPARKLE_KEY=(--ed-key-file "${SPARKLE_KEY_FILE/#\~/$HOME}")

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
  # Sparkle compares CFBundleVersion: an update has to have a higher one.
  if grep -q "<sparkle:version>$BUILD</sparkle:version>" site/appcast.xml 2>/dev/null; then
    echo "Build $BUILD is already in site/appcast.xml. Bump CFBundleVersion in Info.plist." >&2
    exit 1
  fi
  # Make sure the update key can sign before spending minutes on a build and notarising.
  [[ -x "$SPARKLE_BIN/sign_update" ]] || swift package resolve
  PROBE=$(mktemp)
  if ! "$SPARKLE_BIN/sign_update" "${SPARKLE_KEY[@]}" "$PROBE" >/dev/null; then
    rm -f "$PROBE"
    echo "Could not sign with the Sparkle key. Set SPARKLE_KEY_FILE in scripts/local.env (see step 3)." >&2
    exit 1
  fi
  rm -f "$PROBE"
  git fetch -q --tags origin
  PREVIOUS=$(git describe --tags --abbrev=0 HEAD 2>/dev/null || true)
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
scripts/embed-sparkle.sh "$APP" "$BIN" "$IDENTITY" release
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
  # What changed, from the commit subjects since the last release (site-only work left out).
  RANGE=${PREVIOUS:+$PREVIOUS..}HEAD
  NOTES=$(git log --no-merges --format=%s "$RANGE" | grep -vE '^(Site:|Appcast:)' || true)
  [[ -z "$NOTES" ]] && NOTES="Small fixes."

  echo "==> Publishing $TAG"
  # Upload under a fixed name so releases/latest/download/SlideChick.dmg always works.
  UPLOAD=$(mktemp -d)
  cp "$DMG" "$UPLOAD/SlideChick.dmg"
  gh release create "$TAG" "$UPLOAD/SlideChick.dmg" \
    --target "$(git rev-parse HEAD)" \
    --title "SlideChick $VERSION" \
    --notes "$(print -r -- "$NOTES" | sed 's/^/- /')"
  rm -rf "$UPLOAD"

  echo "==> Announcing $VERSION in site/appcast.xml"
  # Signs the exact bytes people will download, with the key in the keychain.
  SIGNATURE=$("$SPARKLE_BIN/sign_update" "${SPARKLE_KEY[@]}" "$DMG")
  python3 - "$VERSION" "$BUILD" "$MIN_OS" "$TAG" "$SIGNATURE" "$NOTES" <<'PY'
import sys, html, os
from email.utils import formatdate
version, build, min_os, tag, signature, notes = sys.argv[1:]
path = "site/appcast.xml"
head = """<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>SlideChick</title>
    <link>https://slidechick.com/</link>
    <description>New versions of SlideChick. Read by the app's updater.</description>
    <language>en</language>
"""
tail = "  </channel>\n</rss>\n"
existing = open(path).read() if os.path.exists(path) else head + tail
items = "".join(f"<li>{html.escape(line)}</li>" for line in notes.splitlines() if line.strip())
url = f"https://github.com/olokoo/slidechick/releases/download/{tag}/SlideChick.dmg"
item = f"""    <item>
      <title>SlideChick {version}</title>
      <pubDate>{formatdate(usegmt=True)}</pubDate>
      <sparkle:version>{build}</sparkle:version>
      <sparkle:shortVersionString>{version}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>{min_os}</sparkle:minimumSystemVersion>
      <description><![CDATA[<ul>{items}</ul>]]></description>
      <enclosure url="{url}" type="application/octet-stream" {signature} />
    </item>
"""
# Newest first, just after the channel's own details.
marker = "    <language>en</language>\n"
assert marker in existing, "site/appcast.xml is missing its <language> line"
open(path, "w").write(existing.replace(marker, marker + item, 1))
PY
  git add site/appcast.xml
  git commit -q -m "Appcast: SlideChick $VERSION"
  git push -q origin HEAD
  # The site deploys itself from the push (Cloudflare). Wait to see it live.
  echo "==> Waiting for slidechick.com/appcast.xml to show $VERSION"
  for i in {1..36}; do
    if curl -fsSL "https://slidechick.com/appcast.xml?$(date +%s)" 2>/dev/null | grep -q "<sparkle:version>$BUILD</sparkle:version>"; then
      echo "Live: installed copies will offer $VERSION at their next check."
      break
    fi
    (( i == 36 )) && echo "Not live after 6 minutes. Check the site's Cloudflare deploy; the commit is pushed." >&2
    sleep 10
  done
fi
echo "done: $DMG"
