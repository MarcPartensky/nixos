# Resolve the IPC socket of the LIVE niri session and repoint @target@ at it.
#
# Run as root by the hermes-niri-ipc-target poller, every 10 s.
#
# Rule 1 (normal): MainPID of the user's niri.service. Authoritative, and the
#   reason we do not trust the environment alone: a nested niri started inside
#   the session is a CHILD of the session compositor (seen on 2026-12-05: two
#   extra `niri --session` children), and such an instance also imports its own
#   NIRI_SOCKET into the systemd user environment, which would misroute the
#   bridge to a compositor nobody sees.
# Rule 2 (fallback): NIRI_SOCKET of the user environment, when the user manager
#   is not reachable through -M.
#
# No socket found (niri not running yet, or session logged out): exit 0 and
# leave the previous symlink alone. A connection then fails, which is the
# honest answer; the next tick repairs it when niri comes back.
set -u

user=@desktopUser@
uid=@desktopUid@
target=@target@

# Targets the user manager of the desktop account.
machine="$user@.host"

pid=$(systemctl --user -M "$machine" show niri.service -p MainPID --value 2>/dev/null)

sock=""
if [ -n "$pid" ] && [ "$pid" != 0 ]; then
  for candidate in /run/user/"$uid"/niri.*."$pid".sock; do
    if [ -S "$candidate" ]; then
      sock="$candidate"
      break
    fi
  done
fi

if [ -z "$sock" ]; then
  sock=$(runuser -u "$user" -- systemctl --user show-environment 2>/dev/null \
    | sed -n 's/^NIRI_SOCKET=//p' | head -n 1)
  if [ ! -S "$sock" ]; then
    sock=""
  fi
fi

if [ -z "$sock" ]; then
  exit 0
fi

if [ "$(readlink "$target" 2>/dev/null)" != "$sock" ]; then
  ln -sfn "$sock" "$target"
  logger -t niri-ipc-bridge "target -> $sock"
fi
