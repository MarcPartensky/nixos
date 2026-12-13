# services/finance-dashboard: spending page (Wise + Chase), computed live.
#
# Chain: Pangolin (finance.marcpartensky.com, SSO) -> newt (tower site)
#          -> 127.0.0.1:9142 (this service).
# From the tailnet, the direct URL is http://100.64.0.3:9142 (no SSO).
#
# The service computes everything at request time: finance_data.py pulls the
# Wise API (card payments, direct debits, balances) and Chase through the
# SimpleFIN bridge, normalises to EUR and caches the raw transactions in
# <dataDir>/cache/dataset.json. finance_dashboard.py then derives the 7-day,
# 30-day, month-to-date and projection figures from that cache, relative to
# the current local date, and renders them as server-side SVG.
#
# No secret is baked in: the Wise token is read from /run/secrets at each
# refresh, the SimpleFIN access URL from the hermes home fallback, so a
# rotated secret needs no rebuild.
#
# Why not Grafana: three sources, a dozen series, one page. A Grafana +
# Prometheus + exporter stack would cost two services and an agent for the
# same picture; a stdlib Python server renders it with the Catppuccin Mocha
# theme and the Lavender accent of the rest of the infra.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.financeDashboard;

  port = 9142;
  domain = "finance.marcpartensky.com";

  # Cache written by this service (dataset.json, fx.json), owned by hermes.
  dataDir = "/var/lib/hermes/workspace/finance";
in {
  options.services.financeDashboard = {
    enable = lib.mkEnableOption "spending tracking page (Wise + Chase)";
  };

  config = lib.mkIf cfg.enable {
    systemd.services.finance-dashboard = {
      description = "Finance dashboard (Wise + Chase, live)";
      wantedBy = ["multi-user.target"];
      after = ["network-online.target"];
      wants = ["network-online.target"];

      serviceConfig = {
        Type = "simple";
        # Runs as hermes: same user as the Hermes cron, which keeps writing
        # dashboard.json and the daily snapshots next to this cache.
        User = "hermes";
        Group = "hermes";
        Environment = [
          "FINANCE_DASHBOARD_HOST=0.0.0.0"
          "FINANCE_DASHBOARD_PORT=${toString port}"
          "FINANCE_DATA_DIR=${dataDir}"
          # Wise + SimpleFIN round trips take a few seconds; a request never
          # waits on them (the last dataset is served while a refresh runs).
          "FINANCE_REFRESH_SECONDS=600"
        ];
        # The whole folder goes into the store: finance_dashboard.py imports
        # finance_data.py, and a single file copied alone would not have this
        # neighborhood (same pitfall as services/usage-dashboard).
        ExecStart = "${pkgs.python3}/bin/python3 ${./.}/finance_dashboard.py";
        Restart = "always";
        RestartSec = 5;
        # First boot without a cache: one blocking Wise + Chase fetch.
        TimeoutStartSec = 120;

        # Hardening: this service only talks to two APIs over HTTPS and
        # serves cleartext HTTP behind newt.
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
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
        # Writable: the transaction cache and the FX cache live here. The
        # secrets stay read-only (default under ProtectSystem=strict).
        ReadWritePaths = [dataDir];
      };
    };

    # The port stays closed at the firewall: access over the tailnet (trusted
    # interface) or via Pangolin SSO through newt, never cleartext from the LAN.
    services.newt.blueprint.proxy-resources.finance-dashboard = {
      name = "finance-dashboard";
      protocol = "http";
      full-domain = domain;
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
        message = "finance-dashboard: port ${toString port} must not be open at the firewall (tailnet access + Pangolin SSO only).";
      }
    ];
  };
}
