# services/capybara: Capybara Runner (capibara.marcpartensky.com), route only.
#
# The app is NOT built here and is not part of the system closure: it runs as a
# k3s pod on this node (Rust backend + the game page, declared by the app's own
# sources, deploy/capybara.yaml), deployed by backend/tools/build.sh.
#
# This module publishes it and nothing else: no nginx vhost, no package, no
# systemd unit. `nix-store -qR /run/current-system | grep capybara` must stay
# empty.
#
# Chain: Pangolin (capibara.marcpartensky.com, SSO ON) -> newt (site tower)
#          -> 127.0.0.1:8917 (the pod, hostNetwork loopback).
# From the tailnet the short name is https://capybara (intra-hosts), which
# bypasses Pangolin and therefore carries no identity: the leaderboard needs the
# SSO headers, so it answers 401 there and the panel says so.
#
# SSO is ON, unlike the first version of this page: the leaderboard lists the
# people logged into the infra, and Badger only injects Remote-Email /
# Remote-Name behind the SSO gate. 8917 is the port the page has always been
# published on, so the resource keeps the same target through the move to k3s.
{
  config,
  lib,
  ...
}: let
  cfg = config.services.capybara;

  port = 8917;
  domain = "capibara.marcpartensky.com";
in {
  options.services.capybara = {
    enable = lib.mkEnableOption "route for Capybara Runner (k3s pod on this node)";
  };

  config = lib.mkIf cfg.enable {
    # Role + database of the leaderboard (the schema is applied by the app's own
    # sql/schema.sql, not by nix). The loopback pg_hba line lives in
    # services/postgres with the other named cleartext exceptions.
    services.postgresql = {
      ensureDatabases = ["capybara"];
      ensureUsers = [
        {
          name = "capybara";
          ensureDBOwnership = true;
        }
      ];
    };

    # The port stays closed in the firewall: access via the tailnet (trusted
    # interface) or via Pangolin/newt, never in clear from the LAN.
    services.newt.blueprint.proxy-resources.capybara = {
      name = "capybara";
      protocol = "http";
      full-domain = domain;
      # ON: the leaderboard is keyed on the identity Zitadel authenticated, and
      # Badger is what injects it upstream. The game itself was public before;
      # that trade is deliberate, not an oversight.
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
        message = "capybara: port ${toString port} must not be open in the firewall (tailnet access + Pangolin only).";
      }
    ];
  };
}
