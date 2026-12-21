# Hermes Desktop connection hygiene on the Mac.
#
# Desktop opens ONE remote `hermes serve --isolated` per connection it remembers
# (ownership id = sha256(installationId + connection scope), electron-main.mjs),
# and respawns it in seconds when it dies, so a stale connection is a permanent
# 270-540 MB process plus a core on tower.
#
# `connections.json` is the list the UI edits; `active-profile.json` keeps a
# `connectionProfiles` map that SURVIVES a deletion. Measured 07/12/2026: three
# SSH entries removed from connections.json still produced four backends on tower
# because active-profile.json still named tower-lan, tower-tun and towerlocal-2.
# Measured 12/12/2026: the registry itself moved to $HERMES_HOME
# (~/.hermes/gateway-connections.json) and the userData pair is only what it
# imported once, so prune.py treats the union of both as live.
#
# This module drops those orphan keys at activation and at every login, before
# the app starts, and points the registry at the one gateway of `gatewayUrl`:
# the same listener the Webapp serves (9123) on tower, so a window opened here is
# the agent of the CLI and Matrix, not a second `hermes serve` of its own. Sign
# in once through that connection: the gate keeps the session cookie 30 days.
#
# NOT declarable here, on purpose: the registry itself. It is app state (per
# install tokens, ids, timestamps) rewritten on every connection change. The seed
# script edits it in place, is a no-op once it matches, and leaves a registry it
# cannot parse alone.
{ lib, config, pkgs, ... }:
let
  cfg = config.my.hermesDesktopConnections;

  store = "~/.hermes/gateway-connections.json";

  prune = pkgs.writeShellScript "hermes-desktop-prune-connections" ''
    exec ${pkgs.python3}/bin/python3 ${./prune.py}
  '';

  seed = pkgs.writeShellScript "hermes-desktop-seed-gateway" ''
    exec ${pkgs.python3}/bin/python3 ${../../shared/hermes-gateway-connection.py} \
      --store ${lib.escapeShellArg store} \
      --url ${lib.escapeShellArg cfg.gatewayUrl} \
      --label ${lib.escapeShellArg cfg.gatewayLabel}
  '';

  # The Rust rebuild backend behind its dedicated intra domain. Secondary on
  # purpose: the Python gateway above stays primary, this entry is the
  # `tower-rust` device marc clicks in the sidebar. Token auth, and the
  # backend itself accepts any token while it stands loopback-only behind
  # the tailnet proxy (empty HERMES_SERVE_TOKEN in hermes-serve).
  rustSeed = pkgs.writeShellScript "hermes-desktop-seed-rust" ''
    exec ${pkgs.python3}/bin/python3 ${../../shared/hermes-gateway-connection.py} \
      --store ${lib.escapeShellArg store} \
      --url ${lib.escapeShellArg cfg.rustUrl} \
      --label ${lib.escapeShellArg cfg.rustLabel} \
      --id hermes-rust \
      --auth-mode token \
      --no-primary
  '';

  # One owner for the registry at login: prune first (an id that no connection
  # answers to), seed second (the gateway we want to land on).
  sync = pkgs.writeShellScript "hermes-desktop-sync-connections" ''
    ${prune} || true
    ${lib.optionalString cfg.seedGatewayConnection ''
      ${seed} || true
    ''}
    ${lib.optionalString cfg.seedRustConnection ''
      ${rustSeed} || true
    ''}
  '';
in {
  options.my.hermesDesktopConnections = {
    enable = lib.mkEnableOption "Drop orphan connection keys from Hermes Desktop state";

    gatewayUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://hermes.intra.marcpartensky.com";
      description = ''
        The one gateway this Mac's desktop must be logged into: the tower
        gateway's own listener (9123), reached over the tailnet proxy, in the
        same process the Webapp and the CLI talk to.
      '';
    };

    gatewayLabel = lib.mkOption {
      type = lib.types.str;
      default = "tower";
      description = "Device name of that gateway in the registry (must be unique).";
    };

    seedGatewayConnection = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Keep `gatewayUrl` as the registry's PRIMARY connection. Edits the live
        registry in place and never removes a connection marc added through the
        UI.
      '';
    };

    rustUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://hermes-rust.intra.marcpartensky.com";
      description = ''
        The Hermes Rust desktop backend (`hermes-serve`) behind its dedicated
        intra domain (modules/intra-hosts.nix). The domain is the stable
        address: traefik-intra forwards it to whatever loopback port or mesh
        node currently runs the backend, so this URL never changes.
      '';
    };

    rustLabel = lib.mkOption {
      type = lib.types.str;
      default = "tower-rust";
      description = "Device name of the Rust backend in the registry.";
    };

    seedRustConnection = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Seed `rustUrl` as a secondary (non-primary) token connection, next to
        the primary Python gateway.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # At switch time, so a rebuild always leaves the app in the wanted state.
    home.activation.hermesDesktopPruneConnections =
      lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        run ${prune} || true
        ${lib.optionalString cfg.seedGatewayConnection "run ${seed} || true"}
        ${lib.optionalString cfg.seedRustConnection "run ${rustSeed} || true"}
      '';

    # At login, before the app is launched by the login item: a leftover key
    # otherwise comes back as a backend on tower for the whole session.
    launchd.agents.hermes-desktop-prune-connections = {
      enable = true;
      config = {
        ProgramArguments = [ "${sync}" ];
        RunAtLoad = true;
        ProcessType = "Background";
      };
    };
  };
}
