# modules/nixos/niri-ipc-bridge: give the Hermes agent account live control of
# marc's niri compositor, over the niri IPC socket.
#
# Why a bridge and not a chmod: the socket lives in /run/user/1000, which
# systemd creates as 0700 marc:users, and niri creates its socket 0600. hermes
# (uid 988) cannot even traverse that directory. Loosening the directory (or
# adding a default ACL) would hand over every socket of marc's session (the
# systemd --user bus, the keyring, the Wayland display), which is far more than
# the compositor. So the access stays local to one socket:
#
#   /run/hermes-niri/niri.sock      socket-activated (0660 marc:hermes), root
#     -> hermes-niri-ipc.service    systemd-socket-proxyd, running as marc
#     -> /run/hermes-niri/target.sock  symlink, resolved per connection
#     -> /run/user/1000/niri.wayland-1.<pid>.sock   the live compositor
#
# The proxy runs as marc because niri only accepts clients of its own uid; the
# client side only needs the group hermes on the listening socket.
#
# The niri socket name carries the pid of the compositor, so it moves at each
# niri restart. hermes-niri-ipc-target (root, long-running poller) repoints
# the symlink every 10 s; because systemd-socket-proxyd resolves its
# destination on every connection, a moved symlink needs no unit restart and
# no dropped listener. The poller used to be a 10 s timer firing a oneshot:
# that restarted the unit (and a runuser PAM session) ~8640 times a day and
# filled the journal even while niri was down.
#
# EXECUTING this bridge is equivalent to running commands as marc (niri actions
# spawn processes), so the group on the socket IS the security boundary here.
#
# Usage from the agent:
#   NIRI_SOCKET=/run/hermes-niri/niri.sock niri msg -j windows
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.my.niriIpcBridge;

  # Where the agent account connects. Read by modules, hermes tools and marc.
  clientSocket = "/run/hermes-niri/niri.sock";
  targetLink = "/run/hermes-niri/target.sock";

  resolve = pkgs.writeShellScript "niri-ipc-resolve" (
    lib.replaceStrings
    ["@desktopUser@" "@desktopUid@" "@target@"]
    [cfg.desktopUser (toString cfg.desktopUid) targetLink]
    (builtins.readFile ./resolve.sh)
  );
  # Long-running poller: one unit start, resolve.sh every 10 s inside.
  poll = pkgs.writeShellScript "niri-ipc-poll" ''
    while true; do
      ${resolve} || true
      sleep 10
    done
  '';

  # Session watchdog: same poller pattern, own script (loop inside).
  watchdog = pkgs.writeShellScript "niri-watchdog" (
    lib.replaceStrings
    ["@desktopUser@"]
    [cfg.desktopUser]
    (builtins.readFile ./watchdog.sh)
  );
in {
  options.my.niriIpcBridge = {
    enable = lib.mkEnableOption "niri IPC bridge (Hermes agent gets compositor control of the desktop user)";

    desktopUser = lib.mkOption {
      type = lib.types.str;
      default = "marc";
      description = "Owning user of the niri session; the proxy connects as this user.";
    };

    desktopUid = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 1000;
      description = "uid of desktopUser, i.e. the XDG_RUNTIME_DIR number.";
    };

    clientGroup = lib.mkOption {
      type = lib.types.str;
      default = "hermes";
      description = "Group allowed to connect to the listening socket (0660).";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [
      # root-owned on purpose: no client account may replace the socket or the
      # symlink, only connect to it.
      "d /run/hermes-niri 0755 root root -"
    ];

    systemd.sockets.hermes-niri-ipc = {
      description = "Niri IPC bridge for the ${cfg.clientGroup} group";
      wantedBy = ["sockets.target"];
      socketConfig = {
        ListenStream = clientSocket;
        SocketUser = cfg.desktopUser;
        SocketGroup = cfg.clientGroup;
        SocketMode = "0660";
        RemoveOnStop = true;
      };
    };

    systemd.services.hermes-niri-ipc = {
      description = "Niri IPC proxy to the live compositor socket of ${cfg.desktopUser}";
      requires = ["hermes-niri-ipc.socket"];
      after = ["hermes-niri-ipc.socket"];
      serviceConfig = {
        ExecStart = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd ${targetLink}";
        User = cfg.desktopUser;
        Restart = "always";
        RestartSec = 1;
        # No filesystem or network namespace: the point is to reach the
        # compositor socket and nothing else, so the only reduction left is
        # hardening of the process itself. ProtectHome must stay "read-only":
        # the value `true` also hides /run/user, i.e. the very socket we relay
        # (measured 05/12/2026: proxyd answered "Permission denied" on connect).
        NoNewPrivileges = true;
        PrivateDevices = true;
        ProtectSystem = "strict";
        ProtectHome = "read-only";
      };
    };

    systemd.services.hermes-niri-ipc-target = {
      description = "Point ${targetLink} at the live niri IPC socket (10 s poller)";
      # Module-level option (a unit key `path=` is ignored): resolve.sh calls
      # systemctl, runuser and logger by bare name.
      path = [
        config.systemd.package
        pkgs.util-linux
        pkgs.gnused
        pkgs.coreutils
      ];
      wantedBy = ["multi-user.target"];
      serviceConfig = {
        Type = "simple";
        ExecStart = "${poll}";
        Restart = "always";
        RestartSec = 5;
      };
    };

    # Restores the graphical session when it died without a logout
    # (terminate-user, crash): SDDM autologin/relogin does not cover a
    # killed sddm-helper, measured 20/12/2026. See watchdog.sh.
    systemd.services.hermes-niri-watchdog = {
      description = "Restore the ${cfg.desktopUser} graphical session if it died without logout";
      path = [
        config.systemd.package
        pkgs.util-linux
        pkgs.coreutils
        pkgs.gawk
      ];
      wantedBy = ["multi-user.target"];
      serviceConfig = {
        Type = "simple";
        ExecStart = "${watchdog}";
        Restart = "always";
        RestartSec = 5;
      };
    };
  };
}
