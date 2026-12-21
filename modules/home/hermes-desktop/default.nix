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
#   - the SESSION (gateway-connection-tokens.json) is separate app state: a
#     fresh install has a correct registry but no signed-in session and loops
#     on "not signed in" (laptop, 20/12/2026). `seedGatewaySession` keeps it
#     declaratively: at activation the shared script runs the gateway's own
#     native PKCE sign-in (basic provider, credentials from the `hermes_env`
#     sops key the system already renders) only when no live entry exists.
#     The running app caches its tokens in memory, so after the FIRST
#     sign-in on a machine whose app is already up, restart the app once;
#     later activations are no-ops (the app owns its sliding refresh).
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
  ]
  ++ lib.optionals cfg.seedRustConnection [ "--keep-url" cfg.rustUrl ];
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

    gatewayPublicUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://hermes.marcpartensky.com";
      description = ''
        Public door of the same gateway, used ONLY as the authorize host of
        the native sign-in (`seedGatewaySession`): the intra door answers
        /auth/native/authorize with a 302 here WITHOUT setting the PKCE
        cookie, so a flow started intra loses its state (measured
        20/12/2026). Tokens are exchanged and used against `gatewayUrl`.
      '';
    };

    seedGatewaySession = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Keep a native sign-in for `gatewayUrl` in
        gateway-connection-tokens.json, minted at activation by the shared
        script (basic provider, credentials from the `hermes_env` sops key).
        Off by default: machines with an interactive session (tower, Mac)
        keep it. Enable on a fresh Linux install, which has no
        gateway-connection-tokens.json and loops on "not signed in" although
        the registry above is already correct.
      '';
    };

    rustUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://hermes-rust.intra.marcpartensky.com";
      description = ''
        The Hermes Rust desktop backend (`hermes-serve`) behind its dedicated
        intra domain (modules/intra-hosts.nix): the stable address every
        Desktop seeds. traefik-intra forwards it to the current backend.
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
        Seed `rustUrl` as a secondary (non-primary) token connection next to
        the primary Python gateway, and keep it out of the prune.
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
    #
    # Session seeding reuses the `hermes_env` sops key the SYSTEM already
    # renders for the gateway (secrets/hermes-agent.yml: dashboard basic auth
    # included, recipients tower+laptop+anywhere+mac, so the laptop decrypts
    # it with its host key exactly like its system secrets). A second
    # consumer of the same key, rendered for marc only; the file itself is
    # never touched. `hermes-webapp.yml` would be the wrong source: tower-only
    # recipients, its declaration would abort the whole laptop activation.
    sops.secrets.hermes_desktop_gateway_env = lib.mkIf cfg.seedGatewaySession {
      sopsFile = ../../../secrets/hermes-agent.yml;
      key = "hermes_env";
    };

    home.activation.hermesDesktopGateway =
      lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        ${lib.optionalString cfg.seedGatewayConnection ''
          run ${pkgs.python3}/bin/python3 ${../../shared/hermes-gateway-connection.py} \
            --store ${lib.escapeShellArg "${cfg.hermesHome}/gateway-connections.json"} \
            --url ${lib.escapeShellArg cfg.gatewayUrl} \
            --label ${lib.escapeShellArg cfg.gatewayLabel} \
            ${lib.escapeShellArgs pruneArgs} || true
        ''}
        ${lib.optionalString cfg.seedRustConnection ''
          run ${pkgs.python3}/bin/python3 ${../../shared/hermes-gateway-connection.py} \
            --store ${lib.escapeShellArg "${cfg.hermesHome}/gateway-connections.json"} \
            --url ${lib.escapeShellArg cfg.rustUrl} \
            --label ${lib.escapeShellArg cfg.rustLabel} \
            --id hermes-rust \
            --auth-mode token \
            --no-primary || true
        ''}
        ${lib.optionalString (cfg.seedGatewaySession && cfg.seedGatewayConnection) ''
          run ${pkgs.python3}/bin/python3 ${../../shared/hermes-gateway-connection.py} \
            --store ${lib.escapeShellArg "${cfg.hermesHome}/gateway-connections.json"} \
            --url ${lib.escapeShellArg cfg.gatewayUrl} \
            --label ${lib.escapeShellArg cfg.gatewayLabel} \
            --native-signin-env-file ${lib.escapeShellArg (config.sops.secrets.hermes_desktop_gateway_env.path or "")} \
            --public-url ${lib.escapeShellArg cfg.gatewayPublicUrl} || true
        ''}
      '';
  };
}
