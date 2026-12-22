# Hermes Rust desktop backend (`hermes-serve`): the Rust rebuild's Desktop
# surface (serve_mvp), loopback only, behind the dedicated intra domain
# `hermes-rust.intra.marcpartensky.com` (modules/intra-hosts.nix, served by
# services/traefik-intra on tower). Every Hermes Desktop seeds that domain as
# the `tower-rust` connection (modules/home-mac/hermes-connections on macOS,
# modules/home/hermes-desktop on Linux), so moving this backend to another
# mesh node or port is one intra-hosts edit and no Desktop change.
#
# The binary is provisioned out of band at `package` (bin/hermes-serve),
# replaced by copying a fresh build over it: nothing compiles on the host
# that runs it. The provider key comes from the shared hermes_env secret
# (OPENROUTER_API_KEY; hermes-serve falls back to it). Loopback + tailnet
# proxy is the gate, so HERMES_SERVE_TOKEN stays empty: token_ok accepts
# every caller when no token is configured.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.hermes-rust-serve;
in
{
  options.services.hermes-rust-serve = {
    enable = lib.mkEnableOption "Hermes Rust desktop backend (hermes-serve)";

    package = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/hermes/hermes-rust/pkg";
      description = "Prefix holding bin/hermes-serve (provisioned binary).";
    };

    host = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Bind address. Loopback: traefik-intra is the only door.";
    };

    port = lib.mkOption {
      # 9120 on tower is the Python backend; the Rust one takes the next free
      # loopback port. Desktops never see it (dedicated intra domain above).
      type = lib.types.port;
      default = 9128;
      description = "Loopback port traefik-intra forwards hermes-rust.intra to.";
    };

    stateDir = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/hermes/hermes-rust";
      description = "Rust backend state (HERMES_HOME below it).";
    };

    model = lib.mkOption {
      type = lib.types.str;
      default = "meta/muse-ember-1.1";
      description = "Model served to Desktop chats (OpenRouter).";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "hermes";
      description = "User owning the state and running the backend.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0750 ${cfg.user} - - -"
      "d ${cfg.stateDir}/home 0750 ${cfg.user} - - -"
      "d ${cfg.stateDir}/pkg/bin 0755 ${cfg.user} - - -"
    ];

    systemd.services.hermes-rust-serve = {
      description = "Hermes Rust desktop backend (hermes-serve)";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];

      environment = {
        HERMES_HOME = "${cfg.stateDir}/home";
        HERMES_SERVE_ADDR = "${cfg.host}:${toString cfg.port}";
        HERMES_SERVE_FS_ROOT = "/home/marc/git";
        HERMES_MVP_MODEL = cfg.model;
        HERMES_MVP_BASE_URL = "https://openrouter.ai/api/v1";
      };
      serviceConfig = {
        # OPENROUTER_API_KEY, read by systemd before the user drop; hermes-serve
        # falls back to it when HERMES_MVP_API_KEY is unset. The optional
        # serve.env (0600, provisioned next to the binary, never in git) carries
        # HERMES_SERVE_TOKEN, the session token every Desktop seeds: with it
        # set, the backend rejects tokenless callers.
        EnvironmentFile = [
          config.sops.secrets."hermes_env".path
          "-${cfg.stateDir}/serve.env"
        ];
        ExecStart = "${cfg.package}/bin/hermes-serve";
        User = cfg.user;
        WorkingDirectory = "${cfg.stateDir}/home";
        Restart = "on-failure";
        RestartSec = 5;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ReadWritePaths = [
          cfg.stateDir
          "/home/marc/git"
        ];
      };
    };

    # Belt and braces next to traefik-intra's trusted-interface firewall: the
    # backend itself never leaves loopback, this only documents the port.
    networking.firewall.allowedTCPPorts = lib.optional (cfg.host == "0.0.0.0") cfg.port;
  };
}
