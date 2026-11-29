#!/bin/zsh
# Renders the link-preview image and iOS home-screen icon with headless Chrome:
#   Tools/share-card.html -> site/og.png (1200x630)
#   Tools/touch-icon.html -> site/apple-touch-icon.png (180x180)
set -e
cd "$(dirname "$0")/.."
CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
render() { # source, output, width, height
  "$CHROME" --headless --disable-gpu --hide-scrollbars --force-device-scale-factor=1 \
    --virtual-time-budget=5000 --window-size="$3,$4" --screenshot="$PWD/$2" "file://$PWD/$1" 2>/dev/null
  echo "wrote $2"
}
render Tools/share-card.html site/og.png 1200 630
render Tools/touch-icon.html site/apple-touch-icon.png 180 180
