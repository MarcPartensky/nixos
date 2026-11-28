# services/event-app: NYC events aggregator (Meetup + Luma).
#
# Chain: Pangolin (event.marcpartensky.com, public, no SSO) -> newt (site tower)
#          -> 127.0.0.1:9180 (this service).
# From the tailnet, the direct URL is http://100.64.0.3:9180 (no SSO).
#
# Why a home-made page: Meetup's own search hides the useful filters (no
# distance from a chosen address, no "free only", no minimum headcount, no
# time-of-day, no per-source split) and says nothing about Luma. Here both
# sources are swept once into one normalized list, and every filter runs in the
# browser (one fetch, no round trip): date window, time of day, radius around
# home or office, source, price, attendees, themes, city, text search, sort.
#
# No data of its own: everything comes from two public endpoints
# (api.meetup.com/gql-ext, api.lu.ma) via sources.py, cached on disk for
# 30 minutes and rebuilt in the background, so a request never waits for a
# sweep (a full sweep takes ~80 s: ~110 HTTP calls). First startup triggers an
# immediate rebuild; /api/refresh forces one.
#
# Code lives in this folder (server.py, sources.py, index.html), the way
# services/ucpa-app does: hermes cannot write to /home/marc/git/<project>, so
# the "own repo + own flake" rule of services/winnie does not apply yet. Move
# the module to builtins.getFlake once /home/marc/git/event-app exists.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.eventApp;

  port = 9180;
  domain = "event.marcpartensky.com";

  # Payload cache: one JSON file (~1.3 MB raw, 230 kB gzipped).
  stateDir = "/var/lib/event-app";

  app = pkgs.stdenvNoCC.mkDerivation {
    pname = "event-app";
    version = "0.1.0";
    src = lib.cleanSource ./.;
    installPhase = ''
      mkdir -p $out/lib/event-app
      cp sources.py server.py index.html $out/lib/event-app/
    '';
  };
in {
  options.services.eventApp = {
    enable = lib.mkEnableOption "NYC events aggregator (Meetup + Luma)";
  };

  config = lib.mkIf cfg.enable {
    systemd.services.event-app = {
      description = "NYC events aggregator (Meetup + Luma), browser-side filters";
      wantedBy = ["multi-user.target"];
      after = ["network-online.target"];
      wants = ["network-online.target"];

      serviceConfig = {
        Type = "simple";
        # Runs as hermes: the app is an agent-built tool, it owns no secrets.
        User = "hermes";
        Group = "hermes";
        Environment = [
          "EVENT_APP_HOST=127.0.0.1"
          "EVENT_APP_PORT=${toString port}"
          "EVENT_APP_STATE=${stateDir}"
          "EVENT_APP_INDEX=${app}/lib/event-app/index.html"
          "EVENT_APP_TTL=1800"
          "EVENT_APP_DAYS=45"
          # Python's zoneinfo needs the tz database: NixOS keeps it outside the
          # store path of python itself.
          "TZDIR=${pkgs.tzdata}/share/zoneinfo"
        ];
        ExecStart = "${pkgs.python3}/bin/python3 ${app}/lib/event-app/server.py";
        Restart = "always";
        RestartSec = 5;
        # The first sweep takes ~80 s and the server starts listening at once:
        # this bound only guards a wedged interpreter.
        TimeoutStartSec = 30;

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
        CapabilityBoundingSet = "";
        AmbientCapabilities = "";
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
        ReadWritePaths = [stateDir];
      };
    };

    systemd.tmpfiles.rules = [
      "d ${stateDir} 0750 hermes hermes -"
    ];

    # The port stays closed in the firewall: access via the tailnet (trusted
    # interface) or via Pangolin/newt, never in clear from the LAN.
    services.newt.blueprint.proxy-resources.event = {
      name = "event";
      protocol = "http";
      full-domain = domain;
      # Deliberately public: the page only shows public listings from Meetup and
      # Luma, and it has no auth of its own. Setting sso-enabled back to true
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
        message = "event-app: port ${toString port} must not be open in the firewall (tailnet access + Pangolin only).";
      }
    ];
  };
}
