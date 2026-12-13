# Hermes Desktop on Linux: the Electron shell of the hermes-agent flake.
#
# The package is the flake input's `desktop` output: Nix builds the shell (no
# download at first launch) and it installs its own XDG entry
# (com.nousresearch.hermes.desktop) with a 1024px icon.
#
# The window runs as marc, so it CANNOT use the shared home
# /var/lib/hermes/.hermes as HERMES_HOME: the sealed install state belongs to
# hermes (.install.lock 0600) and every `hermes` started by marc dies with
# "install state is not writable by this user" (seen in desktop.log on
# 05/12/2026). That is why:
#   - HERMES_HOME points at marc's CLIENT home (/home/marc/.hermes): the app
#     owns its registry, its logs and its window state there;
#   - the agent side is the ONE gateway of the estate, reached over HTTPS:
#     ~/.hermes/gateway-connections.json names https://hermes.intra... as the
#     primary connection (seeded here, at activation and at login), so the
#     window talks to the gateway listener itself (9123) like the Webapp and the
#     Mac do, instead of spawning a `hermes serve` per window.
#     Every OTHER entry is pruned: a leftover ssh connection to hermes@127.0.0.1
#     is a second agent on tower (one `hermes serve --isolated` per connection
#     the app remembers) and the window may land on it instead of the gateway --
#     which is exactly the "desktop cannot reach the gateway" symptom seen on
#     12/12/2026, with two backends alive (pid 4148129, 943570).
# HERMES_DESKTOP_HERMES is the SYSTEM binary: it carries the managed-home fixer
# of services/hermes/default.nix, which the hermes build inside the upstream
# package does not have (upstream chmods the parent of a credential file to
# 0700 on every save).
{ lib, config, inputs, pkgs, ... }:
let
  cfg = config.my.hermesDesktop;
  # The app has TWO possible registries: its own ($HERMES_HOME, authoritative)
  # and the legacy Electron userData one (~/.config/Hermes, written before
  # HERMES_HOME was pinned). Both can carry a stale ssh entry; prune both, and
  # clean the connectionProfiles map of each (~/.hermes/active-profile.json and
  # ~/.config/Hermes/active-profile.json).
  pruneArgs = lib.optionals cfg.pruneForeignConnections [
    "--prune"
    "--profiles"
    "${cfg.hermesHome}/active-profile.json"
    "--profiles"
    "${config.xdg.configHome}/Hermes/active-profile.json"
    "--extra"
    "${config.xdg.configHome}/Hermes/connections.json"
  ];
in
{
  options.my.hermesDesktop = {
    enable = lib.mkEnableOption "Hermes Desktop (Electron shell of the hermes-agent flake)";

    hermesHome = lib.mkOption {
      type = lib.types.str;
      default = "/home/marc/.hermes";
      description = ''
        CLIENT state of the window (registry, logs, window layout). Must stay
        writable by marc: the shared service home is not, see the header.
      '';
    };

    hermesBinary = lib.mkOption {
      type = lib.types.str;
      default = "/run/current-system/sw/bin/hermes";
      description = ''
        Runtime the shell launches locally. The system binary by default: it
        carries the managed-home fixer, see the header.
      '';
    };

    gatewayUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://hermes.intra.marcpartensky.com";
      description = ''
        The one gateway this machine's desktop must be logged into. Same
        listener as the Webapp (9123) served by the gateway, reached through the
        tailnet proxy with the public wildcard certificate (a native client does
        not trust the internal CA).
      '';
    };

    gatewayLabel = lib.mkOption {
      type = lib.types.str;
      default = "tower";
      description = "Device name of the gateway in the registry (must be unique).";
    };

    seedGatewayConnection = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Keep `gatewayUrl` as the registry's PRIMARY connection, rewritten in
        place at every activation (idempotent, never rewrites a registry it
        cannot parse).
      '';
    };

    pruneForeignConnections = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Drop every connection that is not `local` or `gatewayUrl`, and the
        `connectionProfiles` keys of the dropped ids. The app keeps one agent
        per remembered connection: a leftover `ssh` entry to hermes@127.0.0.1
        spawns its own `hermes serve --isolated`, and the window can sit on it
        instead of the gateway.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [
      (inputs.hermes-agent.packages.${pkgs.stdenv.hostPlatform.system}.desktop.override {
        extraEnv = {
          HERMES_DESKTOP_HERMES = cfg.hermesBinary;
          HERMES_HOME = cfg.hermesHome;
          # wofi is spawned by niri, which does not inherit marc's shell
          # sessionVariables: without this hint Electron picks X11 and only works
          # through xwayland-satellite. Same value as modules/home/niri.
          ELECTRON_OZONE_PLATFORM_HINT = "wayland";
        };
      })
    ];

    # The registry is app state, never a declared file: the window rewrites it
    # while running (ids, tokens, timestamps). The script edits it in place and
    # is a no-op the second time, so activation and login can both call it.
    home.activation.hermesDesktopGateway = lib.mkIf cfg.seedGatewayConnection (
      lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        run ${pkgs.python3}/bin/python3 ${../../shared/hermes-gateway-connection.py} \
          --store ${lib.escapeShellArg "${cfg.hermesHome}/gateway-connections.json"} \
          --url ${lib.escapeShellArg cfg.gatewayUrl} \
          --label ${lib.escapeShellArg cfg.gatewayLabel} \
          ${lib.escapeShellArgs pruneArgs} || true
      ''
    );
  };
}
