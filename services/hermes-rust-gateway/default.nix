# Hermes Rust gateway: `hermes-gateway` (OpenAI-compatible API, sessions, cron
# jobs, MCP servers) and, next to it, `hermes-matrix` (encrypted Matrix bridge).
#
# Runs beside the Python gateway, never on its state: HERMES_HOME is
# `stateDir`. Pointing it at /var/lib/hermes/.hermes would fire every cron job
# twice. The bridge needs a Matrix account of its own for the same reason: two
# bridges on @hermes would both answer.
#
# The binaries are provisioned out of band at `package`, like
# services/hermes-rust-serve: nothing compiles on the host that runs them.
# Secrets come from `${stateDir}/gateway.env` alone (0600, never in git). The
# shared hermes_env secret is left out on purpose: it holds the Python
# gateway's own settings, which would override the ones below.
#   API_SERVER_KEY=...        both units, at least 16 characters
#   MODEL_API_KEY=...         Meta, for the fallback route
#   OPENROUTER_API_KEY=...    primary route
#   MATRIX_PASSWORD=...       first login of the bridge only
{
  config,
  lib,
  ...
}:
let
  cfg = config.services.hermes-rust-gateway;
  url = "http://127.0.0.1:${toString cfg.port}";
  bridge = "127.0.0.1:${toString cfg.matrix.port}";
  hardening = {
    User = cfg.user;
    EnvironmentFile = "${cfg.stateDir}/gateway.env";
    Restart = "on-failure";
    RestartSec = 5;
    UMask = "0077";
    NoNewPrivileges = true;
    PrivateTmp = true;
    ProtectSystem = "strict";
  };
in
{
  options.services.hermes-rust-gateway = {
    enable = lib.mkEnableOption "Hermes Rust gateway (hermes-gateway)";

    package = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/hermes/hermes-rust/pkg";
      description = "Prefix holding bin/hermes-gateway and bin/hermes-matrix (provisioned binaries).";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8652;
      description = "Loopback port of the API (the Python gateway owns 8642).";
    };

    stateDir = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/hermes/hermes-rust/gateway";
      description = "HERMES_HOME of the Rust gateway: config.yaml, skills, cron, state.db.";
    };

    model = lib.mkOption {
      type = lib.types.str;
      default = "meta/muse-ember-1.1";
      description = "Primary model (OpenRouter); config.yaml adds fallback_providers.";
    };

    workspaces = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "/home/marc/git" ];
      description = "Directories the agent may write to, besides its state.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "hermes";
      description = "User owning the state and running both units.";
    };

    matrix = {
      enable = lib.mkEnableOption "the Matrix bridge of the Rust gateway (hermes-matrix)";

      homeserver = lib.mkOption {
        type = lib.types.str;
        default = "https://matrix.marcpartensky.com";
        description = "Homeserver URL.";
      };

      userId = lib.mkOption {
        type = lib.types.str;
        example = "@hermes-rs:matrix.marcpartensky.com";
        description = "Account of the bridge; not the one the Python gateway uses.";
      };

      allowedUsers = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        description = "Only these users are listened to.";
      };

      homeRoom = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Room that receives jobs delivered to plain `matrix`.";
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 8653;
        description = "Loopback port the gateway hands deliveries to.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0700 ${cfg.user} - - -"
    ];

    systemd.services.hermes-rust-gateway = {
      description = "Hermes Rust gateway (hermes-gateway)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      environment = {
        HERMES_HOME = cfg.stateDir;
        API_SERVER_HOST = "127.0.0.1";
        API_SERVER_PORT = toString cfg.port;
        HERMES_MVP_MODEL = cfg.model;
        HERMES_MVP_BASE_URL = "https://openrouter.ai/api/v1";
        # The agent's terminal finds the tools of the system.
        PATH = lib.mkForce "/run/wrappers/bin:/run/current-system/sw/bin";
      }
      // lib.optionalAttrs cfg.matrix.enable {
        HERMES_MATRIX_URL = "http://${bridge}";
      };
      serviceConfig = hardening // {
        ExecStart = "${cfg.package}/bin/hermes-gateway";
        WorkingDirectory = cfg.stateDir;
        ReadWritePaths = [ cfg.stateDir ] ++ cfg.workspaces;
      };
    };

    systemd.services.hermes-rust-matrix = lib.mkIf cfg.matrix.enable {
      description = "Matrix bridge of the Hermes Rust gateway (hermes-matrix)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [
        "network-online.target"
        "hermes-rust-gateway.service"
      ];
      environment = {
        HERMES_HOME = cfg.stateDir;
        HERMES_GATEWAY_URL = url;
        HERMES_MATRIX_LISTEN = bridge;
        MATRIX_HOMESERVER = cfg.matrix.homeserver;
        MATRIX_USER_ID = cfg.matrix.userId;
        MATRIX_ALLOWED_USERS = lib.concatStringsSep "," cfg.matrix.allowedUsers;
      }
      // lib.optionalAttrs (cfg.matrix.homeRoom != null) {
        MATRIX_HOME_CHANNEL = cfg.matrix.homeRoom;
      };
      # Same private /tmp as the gateway: the agent sends files it wrote there.
      unitConfig.JoinsNamespaceOf = "hermes-rust-gateway.service";
      serviceConfig = hardening // {
        ExecStart = "${cfg.package}/bin/hermes-matrix";
        ReadWritePaths = [ cfg.stateDir ];
        ProtectHome = "read-only";
      };
    };
  };
}
