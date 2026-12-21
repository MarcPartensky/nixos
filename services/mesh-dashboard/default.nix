# services/mesh-dashboard: page of marc's tailnet (headscale) nodes.
#
# Chain: Pangolin (mesh.marcpartensky.com, SSO) -> newt (site tower)
#          -> 127.0.0.1:9140 (this service).
# From the tailnet, the direct URL is http://100.64.0.3:9140 (no SSO:
# tailscale0 is already a trusted interface, cf. services/tailscale).
#
# Source of truth: `tailscale status --json` read by tower's client, plus
# `tailscale ping` for the real path of each peer (direct vs DERP). Nothing
# is stored: the page is a reflection of the controller's current state.
#
# The service runs as a dedicated system user, without capability and with a
# read-only filesystem (only /var/run/tailscale is mounted
# read-write for the daemon socket). It only reads: no write
# is needed.
{ config, lib, pkgs, ... }:
let
  port = 9140;

  # Marc's machines, the reference list of the page. One entry per device:
  #
  #   name   label shown on the card
  #   role   what the machine is for (one short line)
  #   node   its MagicDNS name on the tailnet (null: not a tailnet node)
  #   tunnel its alias in services/tunnel-health (null: no reverse tunnel)
  #
  # A device that is only reachable through a reverse tunnel (Nix-on-Droid
  # phones and tablet, someone else's Windows PC) still gets a card, showing
  # "no tailnet" plus the tunnel state, instead of vanishing from the page.
  # A device that is declared but seen nowhere (not enrolled, tunnel down)
  # stays on the page as a grey card: that is the signal to go and enroll it.
  # Keep `tunnel` in sync with the endpoints of services/tunnel-health, and
  # the device ports with droid/flake.nix.
  machines = [
    {
      name = "tower";
      role = "homelab: services, exit node, LAN router";
      node = "tower";
      tunnel = "towerlocal";
    }
    {
      name = "vps";
      role = "headscale controller, DERP, internet exit node";
      node = "vps";
      tunnel = null;
    }
    {
      name = "deck";
      role = "Steam Deck (builds, emulation)";
      node = "deck";
      tunnel = null;
    }
    {
      name = "laptop";
      role = "GPU laptop (LLMs, TTS)";
      node = "laptop";
      tunnel = null;
    }
    {
      name = "mac";
      role = "Marc's Mac (omniwm, CDP browser)";
      node = "mac";
      tunnel = "mactun";
    }
    {
      name = "phone";
      role = "Xiaomi 13T Pro, Tailscale app + sshd 8023";
      node = "phone";
      tunnel = "phonetun";
    }
    {
      name = "tablet";
      role = "Lenovo tablet (userspace tailscaled, relay 2226)";
      node = "tablet";
      tunnel = "tablet";
    }
    {
      name = "phone2";
      role = "second phone, Nix-on-Droid via android-tunnel.sh (relay 2303)";
      node = null;
      tunnel = "phone2";
    }
    {
      name = "windows";
      role = "Hugues's Windows PC (Tailscale client + reverse tunnel)";
      node = "windows";
      tunnel = "wintun";
    }
  ];

# Gotify application token for the mesh alerts (a node joining the tailnet,
# going offline, coming back, leaving). It is NOT a sops secret: the root
# oneshot `gotify-pont-provision` (services/gotify-matrix) creates the
# "mesh-dashboard" application through the Gotify API and writes
# /var/lib/gotify-pont/mesh_token, owned by mesh-dash in 0400 (a Gotify
# database rebuilt from scratch re-provisions it at the next switch). The file
# being absent is not an error: the dashboard still measures, notifications are
# logged as skipped, and the header says "Gotify: missing token".
  gotifyTokenPath = "/var/lib/gotify-pont/mesh_token";
  gotifyTokenDir = "/var/lib/gotify-pont";

  # The machine list as a file, NOT an Environment= value: systemd parses
  # Environment= assignments itself (splitting on spaces, stripping quotes),
  # so a JSON value arrives mangled (quotes gone, spaces split) and the
  # service crashes at startup with a JSONDecodeError. A store file is
  # immune to that parsing.
  machinesFile = pkgs.writeText "mesh-dashboard-machines.json" (builtins.toJSON machines);
in
{
  users.users.mesh-dash = {
    isSystemUser = true;
    group = "mesh-dash";
    description = "Tailnet dashboard (reading tailscaled)";
  };
  users.groups.mesh-dash = { };

  systemd.services.mesh-dashboard = {
    description = "Tailnet (headscale) node dashboard";
    wantedBy = [ "multi-user.target" ];
    wants = [ "tailscaled.service" ];
    after = [ "network.target" "tailscaled.service" ];

    # `tailscale` must be in the unit's PATH: the script calls it as a
    # subprocess (status + ping).
    path = [ pkgs.tailscale ];

    serviceConfig = {
      Type = "simple";
      User = "mesh-dash";
      Group = "mesh-dash";
      Environment = [
        "MESH_DASHBOARD_HOST=0.0.0.0"
        "MESH_DASHBOARD_PORT=${toString port}"
        "MESH_DASHBOARD_STATE=/var/lib/mesh-dashboard/state.json"
        # Gotify now lives on anywhere (2026-11-20): the public URL is the only
        # path (Pangolin -> site rack). The application token is provisioned
        # locally by gotify-pont-provision (services/gotify-matrix).
        "MESH_DASHBOARD_GOTIFY_URL=https://gotify.marcpartensky.com"
        "MESH_DASHBOARD_GOTIFY_TOKEN_FILE=${gotifyTokenPath}"
        # Cycles a node must miss before "offline" can be published (anti-flap),
        # and how long it must stay unreachable: 2 min tolerates the short
        # flaps the mesh shows (a node back within about a minute pushes no
        # offline/back-online pair of notifications).
        "MESH_DASHBOARD_DOWN_CONFIRM=2"
        "MESH_DASHBOARD_DOWN_FOR=120"
        # The machine list, single source of the cards (roles, and the link
        # between a card and its tunnel alias). Passed as a file: JSON does
        # not survive systemd's Environment= parsing (quotes stripped).
        "MESH_DASHBOARD_MACHINES_FILE=${machinesFile}"
        # "tunnels" section at the bottom of the page: snapshot written by the
        # services/tunnel-health probe (same host, every 60 s). Read-only:
        # the dashboard measures no tunnel itself.
        "MESH_DASHBOARD_TUNNELS_STATE=/var/lib/tunnel-health/status.json"
      ];

      # Persistent state: "last seen online at" thus survives
      # a service restart (the directory is created and chowned by systemd).
      StateDirectory = "mesh-dashboard";
      StateDirectoryMode = "0750";
      ExecStart = "${pkgs.python3}/bin/python3 ${./mesh_dashboard.py}";
      Restart = "always";
      RestartSec = 3;

      # Hardening: the service only reads a socket and serves only HTTP.
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
      # The tailscale daemon socket (srw-rw-rw-, cf. tailscaled): read and
      # connect; the dashboard's persistent state (StateDirectory) is the only
      # other writable path.
      ReadWritePaths = [ "/var/run/tailscale" "/var/lib/mesh-dashboard" ];
      # Snapshot of the tunnel-health probe, read for the "tunnels" section.
      # The "-" tolerates the directory being absent on the very first start (the
      # probe runs 20 s after boot).
      ReadOnlyPaths = [ "-/var/lib/tunnel-health" "-${gotifyTokenDir}" ];
    };
  };

  # The port stays closed at the firewall: it is reached via the tailnet (
  # trusted tailscale0 interface) or via Pangolin SSO through newt, never in clear
  # from the LAN.
  services.newt.blueprint.proxy-resources.mesh-dashboard = {
    name = "mesh-dashboard";
    protocol = "http";
    full-domain = "mesh.marcpartensky.com";
    auth.sso-enabled = true;
    auth.auto-login-idp = 1; # idp 1 = Zitadel
    targets = [
      {
        hostname = "127.0.0.1";
        port = port;
        method = "http";
        healthcheck = {
          enabled = true;
          hostname = "127.0.0.1";
          port = port;
          path = "/healthz";
          scheme = "http";
          mode = "http";
          method = "GET";
          interval = 30;
          unhealthy-interval = 30;
          timeout = 5;
          healthy-threshold = 1;
          unhealthy-threshold = 3;
        };
      }
    ];
  };

  assertions = [
    {
      assertion = !(lib.elem port config.networking.firewall.allowedTCPPorts);
      message = "mesh-dashboard: port ${toString port} must not be open at the firewall (tailnet + Pangolin SSO access only).";
    }
  ];
}
