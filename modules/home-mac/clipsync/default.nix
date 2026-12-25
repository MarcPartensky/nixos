# Bidirectional clipboard sync, macOS side. Mirror of
# modules/home/clipsync (the Linux/Wayland side): the Mac polls its own
# clipboard with pbpaste and the tower clipboard over SSH (wl-paste via
# the `tower` alias), one loop, temp files only (PNG NUL bytes would be
# mangled by shell variables), two hashes (pushed = what was sent to
# tower, pulled = what was received from tower) to stop the echo loop.
# No extra dependency on the Mac beyond openssh + wl-clipboard on tower:
# pbcopy/pbpaste are system tools. Pull runs before push in each pass,
# so a local copy never overwrites an unread remote one.
# One SSH connection is kept open and shared by every pass (ControlMaster).
# A new one per second meant a full login each time on the other side (sshd,
# PAM, logind, journal): 45 per minute measured on tower on 25/12/2026.
{ pkgs, lib, config, ... }:

let
  cfg = config.my.clipsyncMac;

  script = pkgs.writeShellScript "clipsync-mac" ''
    export PATH="${pkgs.coreutils}/bin:${pkgs.openssh}/bin:/usr/bin:/bin:$PATH"
    TOWER=${lib.escapeShellArg cfg.towerHost}
    STATE="''${XDG_STATE_HOME:-$HOME/.local/state}/clipsync-mac"
    mkdir -p "$STATE"
    PUSHED_FILE="$STATE/pushed.hash"
    PULLED_FILE="$STATE/pulled.hash"
    POLL=1
    MAX_BYTES=''${CLIPSYNC_MAX_BYTES:-10485760}
    TMP=$(mktemp -d "$STATE/tmp.XXXXXX")
    # Shared connection. The keepalive is short on purpose: a pass waiting on a
    # dead connection (sleep, network change) is stuck until it is noticed.
    CTL="$STATE/ssh"
    remote() {
      local host="$1"
      shift
      ssh -o BatchMode=yes -o ConnectTimeout=5 \
        -o ControlMaster=auto -o ControlPersist=60 -o ControlPath="$CTL" \
        -o ServerAliveInterval=5 -o ServerAliveCountMax=2 \
        "$host" "$@"
    }
    trap 'ssh -o ControlPath="$CTL" -O exit "$TOWER" 2>/dev/null; rm -rf "$TMP"' EXIT

    # The tower side needs WAYLAND_DISPLAY; discover it remotely instead of
    # hardcoding wayland-1 (niri picks -0/-1 by socket order).
    tower_get() {
      remote "$TOWER" \
        'export XDG_RUNTIME_DIR=/run/user/1000; for s in /run/user/1000/wayland-*; do case "$s" in *.lock) continue;; esac; WAYLAND_DISPLAY=$(basename "$s"); export WAYLAND_DISPLAY; wl-paste --list-types >/dev/null 2>&1 && break; done; wl-paste --type image/png 2>/dev/null || wl-paste --type text 2>/dev/null' \
        > "$TMP/tower.bin" 2>/dev/null
    }
    tower_set() {
      # $1 is one of two fixed mime types, safe to embed in the remote
      # command. Do NOT pass it as an ssh argument: ssh joins argv into
      # the remote shell line, which would leave $1 empty remotely and
      # make wl-copy copy "_" instead of stdin.
      remote "$TOWER" \
        "export XDG_RUNTIME_DIR=/run/user/1000; for s in /run/user/1000/wayland-*; do case \"\$s\" in *.lock) continue;; esac; WAYLAND_DISPLAY=\$(basename \"\$s\"); export WAYLAND_DISPLAY; wl-paste --list-types >/dev/null 2>&1 && break; done; wl-copy --type '$1'" \
        < "$TMP/push.bin" 2>/dev/null
    }
    hash_file() { shasum -a 256 "$1" 2>/dev/null | cut -d' ' -f1; }
    pushed_hash() { cat "$PUSHED_FILE" 2>/dev/null || true; }
    pulled_hash() { cat "$PULLED_FILE" 2>/dev/null || true; }
    set_pushed() { printf '%s' "$1" > "$PUSHED_FILE"; }
    set_pulled() { printf '%s' "$1" > "$PULLED_FILE"; }
    is_png() {
      local sig
      sig=$(head -c 8 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')
      [ "$sig" = "89504e470d0a1a0a" ]
    }

    pull_tower_to_mac() {
      local h sz type
      tower_get || return 1
      [ -s "$TMP/tower.bin" ] || return 0
      h=$(hash_file "$TMP/tower.bin")
      [ "$h" = "$(pushed_hash)" ] && return 0
      [ "$h" = "$(pulled_hash)" ] && return 0
      if is_png "$TMP/tower.bin"; then
        type=png
      else
        type=txt
      fi
      sz=$(wc -c < "$TMP/tower.bin")
      if [ "$sz" -gt "$MAX_BYTES" ]; then
        set_pulled "$h"
        return 0
      fi
      pbcopy < "$TMP/tower.bin" || return 1
      set_pulled "$h"
      echo "pulled $type $sz bytes from $TOWER"
    }

    push_mac_to_tower() {
      local h sz type
      pbpaste -Prefer png > "$TMP/push.bin" 2>/dev/null || return 1
      [ -s "$TMP/push.bin" ] || return 0
      h=$(hash_file "$TMP/push.bin")
      [ "$h" = "$(pulled_hash)" ] && return 0
      [ "$h" = "$(pushed_hash)" ] && return 0
      if is_png "$TMP/push.bin"; then
        type=image/png
      else
        type=text/plain;charset=utf-8
      fi
      sz=$(wc -c < "$TMP/push.bin")
      if [ "$sz" -gt "$MAX_BYTES" ]; then
        set_pushed "$h"
        return 0
      fi
      tower_set "$type" || return 1
      set_pushed "$h"
      echo "pushed $type $sz bytes to $TOWER"
    }

    echo "clipsync-mac: started, target=$TOWER poll=''${POLL}s max=$MAX_BYTES"

    while true; do
      pull_tower_to_mac || true
      push_mac_to_tower || true
      sleep "$POLL"
    done
  '';
in
{
  options.my.clipsyncMac = {
    enable = lib.mkEnableOption "SSH clipboard sync with the Linux tower (wl-copy/wl-paste)";

    towerHost = lib.mkOption {
      type = lib.types.str;
      default = "tower";
      description = "SSH alias for the Linux tower.";
    };
  };

  config = lib.mkIf cfg.enable {
    # home-manager's launchd module (launchd.agents, not the nix-darwin
    # launchd.user.agents used by darwinConfigurations): it bootstraps the
    # agent into gui/$UID like the omniwm/swiftbar agents above.
    launchd.agents.clipsync-mac = {
      enable = true;
      config = {
        ProgramArguments = [ "${script}" ];
        RunAtLoad = true;
        KeepAlive = true;
        StandardOutPath = "/tmp/clipsync-mac.log";
        StandardErrorPath = "/tmp/clipsync-mac.err";
      };
    };
  };
}
