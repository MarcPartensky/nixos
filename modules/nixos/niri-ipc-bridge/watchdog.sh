# Watchdog for the graphical session of the desktop user.
#
# Why: SDDM autologin (and even Relogin=true) does not bring the desktop
# back when the session is KILLED instead of logged out. Measured
# 20/12/2026: loginctl terminate-user marc (an audio mission wanting a
# fresh PipeWire) took the seat0 session, sddm-helper and niri with it;
# SDDM stayed on the password greeter and niri never restarted. A clean
# logout is handled by SDDM itself, so this loop only acts when BOTH the
# seat session and niri.service are gone (or niri survives without a seat
# session, the orphan case after a bare terminate-session).
#
# Long-running poller (10 s tick), mirroring hermes-niri-ipc-target:
# grace period 60 s of continuous absence before acting, then at most
# one display-manager restart every 5 min, so a broken niri session
# cannot turn this into a restart loop. Actions are logger-only.
set -u

user=@desktopUser@
machine="$user@.host"

bad_since=0
last_try=0

logger -t niri-watchdog "watching seat0 session + niri.service of $user"

while true; do
  seat=$(loginctl list-sessions --no-pager 2>/dev/null \
    | awk -v u="$user" '$3 == u && $4 == "seat0" { print $1; exit }')
  npid=$(systemctl --user -M "$machine" show niri.service \
    -p MainPID --value 2>/dev/null)
  now=$(date +%s)

  if [ -n "$seat" ] && [ -n "$npid" ] && [ "$npid" != "0" ]; then
    bad_since=0
  else
    if [ "$bad_since" = 0 ]; then
      bad_since=$now
    fi
    if [ $((now - bad_since)) -ge 60 ] && [ $((now - last_try)) -ge 300 ]; then
      last_try=$now
      bad_since=0
      logger -t niri-watchdog \
        "no seat session/niri for $user (seat='$seat' niri='$npid'): restart display-manager"
      if [ -n "$npid" ] && [ "$npid" != "0" ]; then
        kill -TERM "$npid" 2>/dev/null
        sleep 3
        kill -0 "$npid" 2>/dev/null && kill -KILL "$npid" 2>/dev/null
      fi
      systemctl restart display-manager
    fi
  fi

  sleep 10
done
