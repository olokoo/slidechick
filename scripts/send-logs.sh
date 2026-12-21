#!/bin/zsh
# Sends everything SlideChick has written about itself on this Mac to another Mac
# over SSH, in one folder: the log, the problem reports (and freeze samples), any
# crash or hang reports macOS made, and a note of the app version and displays.
#
#   scripts/send-logs.sh user@host          send to ~/SlideChick-logs/<this Mac>-<time>/ there
#   scripts/send-logs.sh --dry-run          gather only, and list what would be sent
#
# The destination can also come from SLIDECHICK_LOGS_TO, so a bare
# `scripts/send-logs.sh` works once that is set in your shell profile.
# Needs Remote Login on the receiving Mac (System Settings > General > Sharing).
set -e

DRY=0
DEST=""
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) DEST="$arg" ;;
  esac
done
DEST="${DEST:-${SLIDECHICK_LOGS_TO:-}}"
if (( !DRY )) && [[ -z "$DEST" ]]; then
  echo "Where to? scripts/send-logs.sh user@host (or set SLIDECHICK_LOGS_TO)." >&2
  exit 1
fi

MAC=$(scutil --get LocalHostName 2>/dev/null || hostname -s)
NAME="$MAC-$(date +%Y-%m-%d-%H%M)"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
OUT="$WORK/$NAME"
mkdir -p "$OUT"
LOGS=~/Library/Logs

# The log, and the reports SlideChick saves when it restarts, unsticks or freezes.
[[ -f "$LOGS/SlideChick.log" ]] && cp "$LOGS/SlideChick.log" "$OUT/"
[[ -d "$LOGS/SlideChick Reports" ]] && cp -R "$LOGS/SlideChick Reports" "$OUT/Reports"

# Crashes and hangs macOS itself caught.
mkdir -p "$OUT/DiagnosticReports"
for f in "$LOGS"/DiagnosticReports/SlideChick*(N) "$LOGS"/DiagnosticReports/Retired/SlideChick*(N); do
  cp "$f" "$OUT/DiagnosticReports/"
done
rmdir "$OUT/DiagnosticReports" 2>/dev/null || true

# Which SlideChick, which macOS, which displays.
{
  echo "Collected $(date) on $MAC"
  echo
  sw_vers
  echo "Model: $(sysctl -n hw.model)"
  echo "Up: $(uptime)"
  echo
  for app in /Applications/SlideChick.app ~/Applications/SlideChick.app; do
    [[ -d "$app" ]] || continue
    echo "App: $app"
    echo "  version $(defaults read "$app/Contents/Info" CFBundleShortVersionString 2>/dev/null)" \
         "(build $(defaults read "$app/Contents/Info" CFBundleVersion 2>/dev/null))"
  done
  PID=$(pgrep -x SlideChick || true)
  if [[ -n "$PID" ]]; then
    echo "Running: pid $PID, started $(ps -o lstart= -p "$PID")"
  else
    echo "Running: no"
  fi
  echo
  echo "Displays:"
  system_profiler SPDisplaysDataType 2>/dev/null | grep -E "^\s+(.+):$|Resolution|Main Display|Connection Type" | sed 's/^ *//; s/^/  /'
} > "$OUT/about-this-mac.txt"

if (( DRY )); then
  echo "Would send $NAME:"
  (cd "$WORK" && find "$NAME" -type f | sort | while read -r f; do printf "  %8s  %s\n" "$(du -h "$f" | cut -f1)" "$f"; done)
  exit 0
fi

# One connection: pack here, unpack there.
echo "Sending $NAME to $DEST…"
tar -C "$WORK" -czf - "$NAME" | ssh "$DEST" 'mkdir -p ~/SlideChick-logs && tar -C ~/SlideChick-logs -xzf -'
echo "Done: $DEST:~/SlideChick-logs/$NAME"
