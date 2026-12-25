# Bidirectional clipboard sync between this NixOS Wayland session and the
# Mac (alias `mac`, SSH only). No extra daemon to install on the Mac:
# pbcopy/pbpaste over SSH, polled every second on both sides.
# Payloads move through temp files (never shell variables: PNG bytes with
# NULs would be mangled). Two hashes (last pushed, last pulled) stop the
# echo loop and the push/pull race when both sides change at once.
# wl-clipboard (C) is used, not wl-clipboard-rs: the Rust build stops
# serving the selection ~5s after wl-copy exits, while the C build keeps
# owning it until the clipboard is replaced.
# One SSH connection is kept open and shared by every pass (ControlMaster).
# A new one per second meant a full login each time on the other side (sshd,
# PAM, logind, journal): 45 per minute measured on tower on 25/12/2026.
{ pkgs, lib, config, ... }:

let
  cfg = config.my.clipsync;

  script = pkgs.writeShellScript "clipsync" ''
    export PATH="${pkgs.coreutils}/bin:${pkgs.openssh}/bin:${pkgs.wl-clipboard}/bin:$PATH"
    MAC=${lib.escapeShellArg cfg.macHost}
    STATE="''${XDG_STATE_HOME:-$HOME/.local/state}/clipsync"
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
    trap 'ssh -o ControlPath="$CTL" -O exit "$MAC" 2>/dev/null; rm -rf "$TMP"' EXIT

    mac_get_png() {
      remote "$MAC" \
        "pbpaste -Prefer png" > "$TMP/mac.bin" 2>/dev/null
    }
    mac_set() {
      remote "$MAC" pbcopy \
        < "$TMP/push.bin" 2>/dev/null
    }
    hash_file() { sha256sum "$1" | cut -d' ' -f1; }
    pushed_hash() { cat "$PUSHED_FILE" 2>/dev/null || true; }
    pulled_hash() { cat "$PULLED_FILE" 2>/dev/null || true; }
    set_pushed() { printf '%s' "$1" > "$PUSHED_FILE"; }
    set_pulled() { printf '%s' "$1" > "$PULLED_FILE"; }
    is_png() {
      local sig
      sig=$(head -c 8 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')
      [ "$sig" = "89504e470d0a1a0a" ]
    }

    push_local_to_mac() {
      local types type h sz
      types=$(wl-paste --list-types 2>/dev/null) || return 1
      if printf '%s\n' "$types" | grep -qx 'image/png'; then
        wl-paste --type image/png > "$TMP/push.bin" 2>/dev/null || return 1
        type=png
      else
        wl-paste --type text > "$TMP/push.bin" 2>/dev/null || return 1
        type=txt
      fi
      [ -s "$TMP/push.bin" ] || return 0
      h=$(hash_file "$TMP/push.bin")
      # Skip what we just pulled here, and what we already pushed.
      [ "$h" = "$(pulled_hash)" ] && return 0
      [ "$h" = "$(pushed_hash)" ] && return 0
      sz=$(wc -c < "$TMP/push.bin")
      if [ "$sz" -gt "$MAX_BYTES" ]; then
        set_pushed "$h"
        return 0
      fi
      mac_set || return 1
      set_pushed "$h"
      echo "pushed $type $sz bytes to $MAC"
    }

    pull_mac_to_local() {
      local h sz type
      mac_get_png || return 1
      [ -s "$TMP/mac.bin" ] || return 0
      h=$(hash_file "$TMP/mac.bin")
      # Skip what we just pushed there, and what we already pulled.
      [ "$h" = "$(pushed_hash)" ] && return 0
      [ "$h" = "$(pulled_hash)" ] && return 0
      if is_png "$TMP/mac.bin"; then
        type=image/png
      else
        type=text/plain;charset=utf-8
      fi
      sz=$(wc -c < "$TMP/mac.bin")
      if [ "$sz" -gt "$MAX_BYTES" ]; then
        set_pulled "$h"
        return 0
      fi
      wl-copy --type "$type" < "$TMP/mac.bin" || return 1
      set_pulled "$h"
      echo "pulled $type $sz bytes from $MAC"
    }

    echo "clipsync: started, target=$MAC poll=''${POLL}s max=$MAX_BYTES"

    while true; do
      pull_mac_to_local || true
      push_local_to_mac || true
      sleep "$POLL"
    done
  '';
in
{
  options.my.clipsync = {
    enable = lib.mkEnableOption "SSH clipboard sync with macOS (pbcopy/pbpaste)";

    macHost = lib.mkOption {
      type = lib.types.str;
      default = "mac";
      description = "SSH alias for the Mac.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.user.services.clipsync = {
      Unit = {
        Description = "Clipboard sync between Wayland and macOS (SSH/pbcopy)";
        After = [ "graphical-session.target" ];
      };
      Install.WantedBy = [ "graphical-session.target" ];
      Service = {
        ExecStart = "${script}";
        Restart = "on-failure";
        RestartSec = 5;
      };
    };
  };
}
