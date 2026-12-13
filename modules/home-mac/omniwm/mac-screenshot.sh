#!/bin/sh
# Cmd+Shift+S (OmniWM, marc's Mac): interactive screenshot, saved in
# ~/media/screenshots AND copied to the clipboard. It mirrors niri's Print
# (grim | tee file | wl-copy): one file plus the clipboard.
#
# Trap verified on macOS 26 (28/11/2026): `screencapture -c <file>` does NOT do
# both. With -c the file is never written (rc=0, clipboard filled, nothing on
# disk), so two steps are mandatory. pbcopy cannot take an image either: the
# PNG copy goes through osascript.
#
# OmniWM is the one spawning this script, so macOS attributes the capture to
# OmniWM: without Screen Recording (System Settings > Privacy & Security >
# Screen & System Audio Recording) screencapture fails immediately with
# "could not create image from display" and nothing appears. Every step is
# logged in ~/Library/Logs/hermes/mac-screenshot.log, so a silent failure is
# always explainable after the fact.

PATH="/usr/bin:/bin:/usr/sbin:/sbin"
export PATH

log_dir="$HOME/Library/Logs/hermes"
log_file="$log_dir/mac-screenshot.log"
mkdir -p "$log_dir" 2>/dev/null

log() {
  [ -d "$log_dir" ] && printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$log_file"
}

dir="$HOME/media/screenshots"
mkdir -p "$dir" || exit 1
f="$dir/$(date +%Y-%m-%d_%H-%M-%S).png"

# Interactive: Esc cancels (rc != 0, no file), which stays quiet. When
# screencapture printed something, it is a real failure (permissions): log it.
err="$(mktemp /tmp/mac-screenshot.XXXXXX)"
log "start -> $(basename "$f")"
if ! screencapture -i "$f" 2>"$err"; then
  if [ -s "$err" ]; then
    log "FAILED screencapture: $(tr '\n' ' ' <"$err")"
    # Visible on purpose: a denied permission is silent otherwise (OmniWM is
    # the process macOS checks, so the grant has to be on OmniWM).
    /usr/bin/osascript -e 'display dialog "macOS a refusé la capture. Autorise OmniWM dans Réglages > Confidentialité et sécurité > Enregistrement de l’écran et de l’audio du système, puis relance OmniWM." with title "mac-screenshot" buttons {"OK"} default button 1' >/dev/null 2>&1
  else
    log "cancelled"
  fi
  rm -f "$err"
  exit 0
fi
rm -f "$err"
[ -s "$f" ] || {
  log "FAILED no file written"
  exit 0
}

# <<class PNGf>>: the clipboard gets the IMAGE, not the path.
if osascript -e "set the clipboard to (read (POSIX file \"$f\") as «class PNGf»)"; then
  log "ok $(wc -c <"$f" | tr -d ' ') bytes + clipboard"
else
  log "warn saved file but clipboard copy failed"
fi
