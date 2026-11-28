# SlideChick

Slide between your windows. SlideChick puts every window on your Mac in one row; swipe three fingers left or right to move along it.

https://slidechick.com

## What it does

- **Swipe to slide.** Three fingers left or right. The row snaps to a window and focuses it.
- **Overview.** Three fingers up shows every window in order. Click to jump, drag to reorder.
- **Six standard widths.** Quarter, third, half, two thirds, three quarters, full.
- **Resize with the mouse.** Drag an edge and the neighbours follow. Drag a title bar to reorder.
- **Widths per display.** Each display remembers its own widths.
- **Focus ring.** An outline on the focused window, in a colour you pick.

## Shortcuts

| Keys | Action |
|---|---|
| ⌃⌥← / ⌃⌥→ | Focus the window to the left or right |
| ⌃⌥⇧← / ⌃⌥⇧→ | Move the window left or right |
| ⌃⌥1 to ⌃⌥6 | Set the width, quarter to full |
| ⌃⌥− / ⌃⌥= | Narrower or wider |
| ⌃⌥↑ | Open the overview |

The modifier can be changed to ⌃⌥⌘, or shortcuts turned off, in Settings.

## Requirements

macOS 14 or later, and two permissions:

- **Accessibility**, to move and resize windows.
- **Screen Recording**, for the slide animation. Without it, windows jump into place.

SlideChick makes no network connections.

## Building

You need Xcode's command-line tools.

```sh
scripts/build.sh
open build/SlideChick.app
```

macOS ties the two permissions to the app's signature. To keep them across rebuilds, put a signing certificate in `scripts/local.env`:

```sh
SIGN_ID="Apple Development: Your Name (TEAMID)"
```

## Releasing

`scripts/release.sh` builds for Apple silicon and Intel, signs with a Developer ID certificate, notarises, and leaves `dist/SlideChick-<version>.dmg`.

It reads the certificate's name and the notarisation credential from `scripts/local.env`. The top of the script lists what to put there. Run `scripts/release.sh --no-notary` first to check signing and packaging without waiting on Apple.

To ship a version, bump `CFBundleShortVersionString` in `Info.plist`, commit and push, then run `scripts/release.sh --publish`. It creates the GitHub release `v<version>` with the DMG attached as `SlideChick.dmg`, which the website's download button always points to.

## Layout

- `Sources/SlideChick` is the app.
- `Tools/make-icon.swift` draws the app icon.
- `site/` is the website.

## Licence

MIT. See [LICENSE](LICENSE).
