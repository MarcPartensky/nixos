# services/ucpa-app: UCPA stays search interface.
#
# Chain: Pangolin (ucpa.marcpartensky.com, public, no SSO) -> newt (site tower)
#          -> 127.0.0.1:9175 (k3s pod `ucpa`).
# From the tailnet, the direct URL is http://100.64.0.3:9175 (no SSO).
#
# Why a home-made page: ucpa.com hides prices behind a date
# selector, only shows season minima, does not filter either the formulas (Mini /
# Half-time / Full-time) nor the age, and mixes sessions with and without
# transport. Here the catalog is swept once, all sessions dated with
# price and seats, and filtering happens in the browser (no round-trip).
#
# The app is not packaged here: it lives in its own repository
# (/home/marc/git/ucpa), a Rust binary built on the laptop and run in a k3s pod
# by `just deploy`. This module only declares what the pod relies on: the
# Postgres database, the state directory and the Pangolin route, so iterating on
# the app never needs a rebuild.
{
  config,
  lib,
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

    # No unit here: the server is a Rust binary in the k3s pod `ucpa`
    # (backend/deploy/prod-pod.yaml in the app repo), started by `just deploy`.
    # The Python unit that used to hold the port is gone since 24/12/2026.

    systemd.tmpfiles.rules = [
      # Group-writable, so `just deploy` works as marc or hermes without root.
      "d ${appDir} 2775 hermes dev -"
      "d ${stateDir} 0750 hermes hermes -"
      # Hermes' old systemd --user unit steps aside as long as this file exists,
      # so it never fights the pod for port 9175.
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
