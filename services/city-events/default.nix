# services/city-events: the NYC events aggregator (Meetup + Luma + Partiful +
# Eventbrite), routed to the pod that serves it.
#
# The app is NOT built here and is not part of the system closure: it runs as a
# k3s pod on this node (Rust backend + front, declared by its own repo at
# /home/marc/git/city-events, backend/deploy/prod-pod.yaml, deployed by
# backend/deploy/deploy-prod.sh). This module only publishes it.
#
# Chain: Pangolin (event.marcpartensky.com, public, no SSO) -> newt (site tower)
#          -> 127.0.0.1:9180 (the prod pod).
# From the tailnet, the direct URL is http://100.64.0.3:9180 (no SSO).
#
# 9180 is the port the app has always been published on, so the Pangolin resource
# is unchanged by the move from the Python service to the pod.
#
# The Python service (services/event-app) is gone, replaced by the Rust port,
# which serves the same routes: /api/events, /api/ics, /feed.ics, /healthz. The
# Python was the only owner of the Zitadel login and the swipe taste model; both
# were enabled but never used (no users/, no taste.json in /var/lib/event-app) and
# the Rust has no replacement for them yet.
{
  config,
  lib,
  ...
}: let
  cfg = config.services.cityEvents;

  port = 9180;
  domain = "event.marcpartensky.com";
in {
  options.services.cityEvents = {
    enable = lib.mkEnableOption "route for the NYC events aggregator (k3s pod on this node)";
  };

  config = lib.mkIf cfg.enable {
    # The port stays closed in the firewall: access via the tailnet (trusted
    # interface) or via Pangolin/newt, never in clear from the LAN.
    services.newt.blueprint.proxy-resources.event = {
      name = "event";
      protocol = "http";
      full-domain = domain;
      # Deliberately public: the page only shows public listings from Meetup,
      # Luma, Partiful and Eventbrite, and it has no auth of its own. Setting
      # sso-enabled back to true puts the domain behind the Pangolin dashboard
      # again.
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
        message = "city-events: port ${toString port} must not be open in the firewall (tailnet access + Pangolin only).";
      }
    ];
  };
}
