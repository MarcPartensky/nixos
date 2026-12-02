# Firefox Sync storage (syncstorage-rs: the storage itself + the tokenserver)
# for marc's LibreWolf / Firefox clients.
#
# Authentication is the self-hosted Firefox Accounts server (services/fxa): the
# client signs in there, the tokenserver verifies the OAuth token it receives
# against that server's JWKS (settings at the bottom of this file) and hands
# back a node URL pointing here, so the DATA (bookmarks, history, passwords,
# tabs, add-ons) lives on tower. Client prefs that have to point at these
# servers:
#   identity.sync.tokenserver.uri      = https://sync.marcpartensky.com/1.0/sync/1.5
#   identity.fxaccounts.remote.root    = https://www.fxa.marcpartensky.com/
#
# The nixpkgs module only speaks MySQL/MariaDB, hence the second database
# engine on tower (nothing else here uses it). The database and its role are
# created by the module itself (database.createLocally defaults to true).
{
  config,
  pkgs,
  ...
}: let
  domain = "sync.marcpartensky.com";
  port = 5000;
in {
  services.mysql = {
    enable = true;
    package = pkgs.mariadb;
    # MariaDB binds 0.0.0.0 by default. Loopback only: the syncstorage unit
    # reaches it over the unix socket, and tailscale0/ygg are trusted
    # interfaces in the firewall (they would otherwise expose 3306 to the mesh).
    settings.mysqld."bind-address" = "127.0.0.1";
  };

  # The unit reads a systemd EnvironmentFile carrying two secrets, kept in
  # secrets/firefox-sync.yml (tower recipient only, so the file can be written
  # from tower with the public key alone). They are rendered here because the
  # file systemd opens must hold the VALUES, not the paths.
  sops.secrets.firefox_sync_master_secret = {
    sopsFile = ../../secrets/firefox-sync.yml;
    key = "master_secret";
  };
  sops.secrets.firefox_sync_fxa_metrics_hash_secret = {
    sopsFile = ../../secrets/firefox-sync.yml;
    key = "fxa_metrics_hash_secret";
  };
  sops.templates."firefox-sync.env" = {
    mode = "0400";
    content = ''
      SYNC_MASTER_SECRET=${config.sops.placeholder.firefox_sync_master_secret}
      SYNC_TOKENSERVER__FXA_METRICS_HASH_SECRET=${config.sops.placeholder.firefox_sync_fxa_metrics_hash_secret}
    '';
  };

  services.firefox-syncserver = {
    enable = true;
    secrets = config.sops.templates."firefox-sync.env".path;
    logLevel = "info";
    singleNode = {
      enable = true;
      # This URL is written into the tokenserver's `nodes` table and handed to
      # the clients as their api_endpoint: it must be the address THEY reach
      # (the public name over https), not the loopback one.
      hostname = domain;
      url = "https://${domain}";
      # No nginx vhost: Pangolin (newt) serves the public name below and keeps
      # the Host header, which Hawk authentication requires.
      enableNginx = false;
      # Accounts allowed before the tokenserver refuses new ones.
      capacity = 10;
    };
  };

  # Pangolin public resource (newt, "tower" site): the domain proxies to the
  # loopback port. SSO is DISABLED on purpose: the sync client is not a browser
  # navigation (a forward-auth redirect would break it), every endpoint is
  # authenticated by the Mozilla OAuth token (/1.0/sync/1.5) or by the token
  # the tokenserver hands out (/1.5/<uid>/...), and the service exposes no UI.
  # Without a declared healthcheck Pangolin probes /healthz, which this server
  # does not serve (it answers /__heartbeat__): the target would be marked
  # unhealthy and the domain would answer "no available server".
  services.newt.blueprint.proxy-resources.firefox-sync = {
    name = "firefox-sync";
    protocol = "http";
    full-domain = domain;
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
          path = "/__heartbeat__";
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
}
