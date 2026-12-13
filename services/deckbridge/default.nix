# services/deckbridge: publishes the Nextcloud Deck <-> Hermes kanban bridge.
#
# The app is neither built here nor part of the system closure: it is a Rust
# binary in /var/lib/hermes/deckbridge-prod, mounted into a k3s pod
# (repo /home/marc/git/deckbridge, deploy/deckbridge.yaml, deployed by
# deploy/deploy.sh). A rebuild of tower never compiles it.
#
# This module holds the infrastructure half - route, healthcheck, Postgres
# role and database - because a NixOS module cannot import a file from a path
# outside the flake in pure evaluation mode. The app repo keeps the pod
# manifest, the config and the deploy script.
#
# Chain: Pangolin (deckbridge.marcpartensky.com, SSO) -> newt (site tower)
#          -> 127.0.0.1:9156 (the pod, hostNetwork).
{
  config,
  lib,
  ...
}:
let
  cfg = config.services.deckbridge;
  port = 9156;
  domain = "deckbridge.marcpartensky.com";
in
{
  options.services.deckbridge = {
    enable = lib.mkEnableOption "route for deckbridge (Nextcloud Deck <-> Hermes kanban sync pod)";
    port = lib.mkOption {
      type = lib.types.port;
      default = port;
      description = "Loopback port the pod listens on.";
    };
  };

  config = lib.mkIf cfg.enable {
    services.newt.blueprint.proxy-resources.deckbridge = {
      name = "deckbridge";
      protocol = "http";
      full-domain = domain;
      # The page can trigger a real sync pass: keep it behind the SSO.
      auth.sso-enabled = true;
      targets = [
        {
          hostname = "127.0.0.1";
          port = cfg.port;
          method = "http";
          healthcheck = {
            enabled = true;
            hostname = "127.0.0.1";
            port = cfg.port;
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

    # The bridge writes only its own bookkeeping; the kanban databases stay
    # owned by the hermes user (the pod runs with that uid).
    services.postgresql.ensureDatabases = [ "deckbridge" ];
    services.postgresql.ensureUsers = [
      {
        name = "deckbridge";
        ensureDBOwnership = true;
      }
    ];

    assertions = [
      {
        assertion = !(lib.elem cfg.port config.networking.firewall.allowedTCPPorts);
        message = "deckbridge: port ${toString cfg.port} must stay closed in the firewall (tailnet + Pangolin only).";
      }
    ];
  };
}
