# services/ucpa-app: UCPA stays search interface.
#
# Chain: Pangolin (ucpa.marcpartensky.com, public, no SSO) -> newt (site tower)
#          -> 127.0.0.1:9175 (this service).
# From the tailnet, the direct URL is http://100.64.0.3:9175 (no SSO).
#
# Why a home-made page: ucpa.com hides prices behind a date
# selector, only shows season minima, does not filter either the formulas (Mini /
# Half-time / Full-time) nor the age, and mixes sessions with and without
# transport. Here the catalog is swept once, all sessions dated with
# price and seats, and filtering happens in the browser (no round-trip).
#
# No data of its own: everything comes from UCPA's public API via the SAME
# client as the MCP server (mcp/modules/ucpa.py, imported by path). A single
# piece of code talks to UCPA in the repo, so a single place to fix when the
# site moves.
#
# The catalog is cached on disk per date window (3 h) and
# rebuilt in the background: a request never stays 70 s on a
# sweep. First startup = an immediate rebuild.
#
# The code is not packaged here: it lives in its own repository
# (/home/marc/git/ucpa) and is deployed to /var/lib/hermes/ucpa-prod/app by
# `just deploy` (rsync + restart). This module only declares the unit, the
# state directory and the Pangolin route, so iterating on the app never needs
# a rebuild.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.ucpaApp;

  port = 9175;
  domain = "ucpa.marcpartensky.com";

  # Catalog cache, accounts, votes and the code itself. The code is NOT
  # packaged in the store: the app lives in its own repository
  # (/home/marc/git/ucpa) and this directory is filled by `just deploy`, so a
  # change is an rsync plus a restart, never a NixOS rebuild.
  stateDir = "/var/lib/hermes/ucpa-prod/state";
  appDir = "/var/lib/hermes/ucpa-prod/app";

  # The room's data (members, candidates, rankings, approvals) lives in
  # Postgres, not in the state directory: one role, one database, owned by the
  # role so the binary can create its own tables at startup (sql/schema.sql is
  # `create table if not exists` everywhere). The state directory keeps only the
  # catalog cache, which is a copy of UCPA's public API.
  dbName = "ucpa";
in {
  options.services.ucpaApp = {
    enable = lib.mkEnableOption "UCPA stays search interface";
  };

  config = lib.mkIf cfg.enable {
    # Declarative database + role: the switch creates them, the binary only
    # creates tables inside (idempotent schema, applied on every start).
    services.postgresql.ensureDatabases = [dbName];
    services.postgresql.ensureUsers = [
      {
        name = dbName;
        ensureDBOwnership = true;
      }
    ];

    systemd.services.ucpa-app = {
      description = "UCPA stays browser + group week vote (ski/snowboard)";
      wantedBy = ["multi-user.target"];
      after = ["network-online.target"];
      wants = ["network-online.target"];

      serviceConfig = {
        Type = "simple";
        # Runs as hermes: it thus shares the MCP server's disk cache
        # (~/.local/state/ucpa-mcp/cache), so one sweep serves both.
        User = "hermes";
        Group = "hermes";
        Environment = [
          "UCPA_APP_HOST=127.0.0.1"
          "UCPA_APP_PORT=${toString port}"
          "UCPA_APP_STATE=${stateDir}"
          "UCPA_APP_INDEX=${appDir}/index.html"
          "UCPA_VOTE_HTML=${appDir}/vote.html"
          "UCPA_VOTE_DB=${stateDir}/vote.db"
          "UCPA_VOTE_USERS=${stateDir}/users.json"
          # One group = one ranking. The owner is marc, proved by Zitadel
          # (OIDC, public client + PKCE) or by the secret admin link whose
          # token lives in ${stateDir}/admin-token.
          "UCPA_VOTE_GROUP=ucpa-fevrier"
          "UCPA_VOTE_OWNER=marc"
          "UCPA_ADMIN_TOKEN=${stateDir}/admin-token"
          "UCPA_OIDC_ISSUER=https://auth.marcpartensky.com"
          "UCPA_OIDC_CLIENT_ID=402507775885771052"
          "UCPA_OIDC_REDIRECT=https://ucpa.marcpartensky.com/api/vote/auth/oidc/callback"
          "UCPA_OIDC_ALLOW=314403750725353478,marc@marcpartensky.com"
          "UCPA_VOTE_FROM=2027-02-01"
          "UCPA_VOTE_TO=2027-03-31"
          "UCPA_MODULE=${appDir}/ucpa.py"
        ];
        ExecStart = "${pkgs.python3}/bin/python3 ${appDir}/server.py";
        WorkingDirectory = appDir;
        Restart = "always";
        RestartSec = 5;
        # The first sweep takes ~70 s; we give it some margin.
        TimeoutStartSec = 120;

        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = false; # the MCP client cache lives in ~hermes
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        CapabilityBoundingSet = "";
        AmbientCapabilities = "";
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
        ReadWritePaths = [stateDir];
      };
    };

    systemd.tmpfiles.rules = [
      "d ${appDir} 0755 hermes hermes -"
      "d ${stateDir} 0750 hermes hermes -"
      # Until this file exists the app is served by hermes' systemd --user unit
      # (deploy/ucpa-app.service in the ucpa repo). Creating it here makes that
      # unit step aside, so the two never fight for port 9175.
      "f /var/lib/hermes/ucpa-prod/system-unit-owns-port 0644 root root -"
    ];

    # The port stays closed in the firewall: access via the tailnet (trusted
    # interface) or via Pangolin/newt, never in clear from the LAN.
    services.newt.blueprint.proxy-resources.ucpa = {
      name = "ucpa";
      protocol = "http";
      full-domain = domain;
      # Deliberately public: the page only shows UCPA's public catalog and
      # prices, and it has no auth of its own. Setting sso-enabled back to true
      # puts the domain behind the Pangolin dashboard again.
      auth.sso-enabled = false;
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
        message = "ucpa-app: port ${toString port} must not be open in the firewall (tailnet access + Pangolin only).";
      }
    ];
  };
}
