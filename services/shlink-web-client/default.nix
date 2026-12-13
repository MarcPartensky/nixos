# services/shlink-web-client/default.nix
# Shlink administration web client (github.com/shlinkio/shlink-web-client)
# on shlink.marcpartensky.com.
#
# Shlink itself has NO UI (services/shlink only exposes the REST API on
# s.marcpartensky.com): this container serves the official React PWA. Everything goes from
# the BROWSER to the API (the app is 100% client), so the container needs
# no outbound network access and persists nothing: the state (servers, API
# key) lives in the browser's localStorage.
#
# Pangolin SSO ACTIVE here, unlike s.marcpartensky.com: a short link
# must resolve for anyone, an admin console must not. The Shlink API is
# already protected by its key, this protects the interface that manipulates it.
#
# No nixpkgs package: OCI container (nginx:alpine + static build), same
# pattern as services/aonsoku and services/chhoto.
#
# The server IS pre-configured, from sops: without BOTH
# SHLINK_SERVER_URL and SHLINK_SERVER_API_KEY the image writes
# `[]` into servers.json (scripts/docker/servers_from_env.sh, run in
# /docker-entrypoint.d), and the PWA then shows its "Welcome! Add a
# server" onboarding on every device whose localStorage is empty.
# The two lines below are therefore rendered at activation into
# /run/secrets/rendered/shlink-web-client.env (0400 hermes, read by the
# quadlet's EnvironmentFile) and never live in the store or in git.
#
# Cost, accepted: /servers.json is a static file in the web root, so the
# API key is readable over HTTP — behind the Pangolin/Zitadel SSO of this
# domain only, and it is the same key the browser would store anyway after
# adding the server by hand. If that ever matters, the alternative is a
# loopback nginx in front that injects X-Api-Key server-side with a dummy
# key in servers.json (the console calls /rest/v3 same-origin).
{
  config,
  lib,
  pkgs,
  ...
}: let
  port = 8100;
  domain = "shlink.marcpartensky.com";
in {
  # Container taken out of the host conf: services/quadlets/containers.nix (entry
  # `shlink-web-client`, migrated = true), podman quadlet
  # `shlink-web-client.service`. Changing the image no longer requires an eval or
  # switch. Takeover: `just deploy shlink-web-client --takeover` BEFORE the
  # switch that removes this block.
  #
  # Stays here, and must stay: the newt/Pangolin route below.

  # Server pre-configured for the PWA (see the header): the two env vars
  # are required TOGETHER for the image to write servers.json. Read by the
  # quadlet through EnvironmentFile=, so owner hermes and 0400.
  sops.templates."shlink-web-client.env" = {
    owner = "hermes";
    group = "hermes";
    mode = "0400";
    content = ''
      SHLINK_SERVER_URL=https://s.marcpartensky.com
      SHLINK_SERVER_NAME=marcpartensky
      SHLINK_SERVER_API_KEY=${config.sops.placeholder.shlink_api_key}
    '';
  };

  # Public exposure: shlink.marcpartensky.com -> 127.0.0.1:8100, with
  # Pangolin SSO (Zitadel) like the other UIs.
  # NB: `auth.auto-login-idp` (blueprint field of Pangolin 1.21, idp 1 =
  # Zitadel) keeps the proxy's own login page out of the path: the gate goes
  # straight to account.marcpartensky.com.
  services.newt.blueprint.proxy-resources.shlink-admin = {
    name = "shlink-admin";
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
          path = "/";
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

  # -- Guard rails -------------------------------------------------------
  assertions = [
    {
      # The port must stay on loopback: the UI has no password of its own,
      # the only bulwark is the proxy (SSO) and therefore the absence of LAN exposure.
      assertion = !(lib.elem port config.networking.firewall.allowedTCPPorts);
      message = "shlink-web-client: port ${toString port} must not be opened to the firewall (exposure only via Pangolin/newt).";
    }
  ];
}