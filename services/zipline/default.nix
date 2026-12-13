# Zipline (github.com/diced/zipline): self-hosted file CDN + share links.
#
# Replaces the in-house droplify (services/droplify, drop.marcpartensky.com)
# for FILES (images, PDF, archives): Postgres-native (drizzle + node-postgres),
# accounts, OIDC login against Zitadel, per-file password, expiration and
# max-views, public/private folders, API tokens. It does NOT replace droplify
# for HTML pages: the /raw route sets `Content-Security-Policy: sandbox`
# (hardcoded in src/lib/api/contentSecurity.ts), so inline <script> never runs
# and droplify keeps hosting interactive pages.
#
# Public name zip.marcpartensky.com (Pangolin resource declared in
# services/newt, SSO OFF because Zipline authenticates by itself through
# Zitadel and public share links must stay readable anonymously), also served
# on the tailnet by the internal proxy (modules/intra-hosts.nix).
{ config, pkgs, lib, ... }:
let
  port = 3905;
  stateDir = "/var/lib/zipline";
  # Zitadel: project "Zipline", role "zipline", OIDC web app
  # 402146485082259756 (created 02/12/2026 with the management API; the client
  # id is stable, the secret lives in secrets/zipline.yml).
  oidcClientId = "402146485082325292";
in
{
  services.postgresql = {
    ensureDatabases = [ "zipline" ];
    ensureUsers = [{
      name = "zipline";
      ensureDBOwnership = true;
    }];
  };

  users.users.zipline = {
    isSystemUser = true;
    group = "zipline";
    home = stateDir;
  };
  users.groups.zipline = { };

  # Dedicated sops file: written from tower with the PUBLIC age key alone
  # (same rule as secrets/firefox-sync.yml), so no age private key is needed.
  sops.secrets.zipline_core_secret = {
    owner = "zipline";
    mode = "0400";
    sopsFile = ../../secrets/zipline.yml;
    key = "core_secret";
  };
  sops.secrets.zipline_oidc_client_secret = {
    owner = "zipline";
    mode = "0400";
    sopsFile = ../../secrets/zipline.yml;
    key = "oidc_client_secret";
  };
  sops.templates."zipline.env" = {
    owner = "zipline";
    mode = "0400";
    content = ''
      CORE_SECRET=${config.sops.placeholder.zipline_core_secret}
      OAUTH_OIDC_CLIENT_SECRET=${config.sops.placeholder.zipline_oidc_client_secret}
    '';
  };

  systemd.services.zipline = {
    description = "Zipline (file CDN)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" "postgresql.service" ];
    requires = [ "postgresql.service" ];

    # DATASOURCE_TYPE is deliberately ABSENT.
    # Measured on 02/12/2026 with the store binary 4.7.0 and an empty
    # environment: as soon as DATASOURCE_TYPE=local is set, the compiled config
    # clears `datasource.local.directory` and falls back to `./uploads`
    # resolved against the read-only store, which dies with
    #   EACCES: permission denied, mkdir '/nix/store/.../share/zipline/uploads'
    # Without DATASOURCE_TYPE the type defaults to local and
    # DATASOURCE_LOCAL_DIRECTORY is honoured. (The nixpkgs module
    # services.zipline sets DATASOURCE_TYPE=local, hence it cannot be used
    # as-is.)
    environment = {
      NODE_ENV = "production";
      CORE_HOSTNAME = "127.0.0.1";
      CORE_PORT = toString port;
      # Links handed out by the API must be the public https ones, not
      # http://127.0.0.1:3905.
      CORE_RETURN_HTTPS_URLS = "true";
      CORE_DEFAULT_DOMAIN = "zip.marcpartensky.com";
      DATASOURCE_LOCAL_DIRECTORY = "${stateDir}/uploads";
      CORE_TEMP_DIRECTORY = "${stateDir}/tmp";
      # Unix socket + peer auth (the unit runs as the `zipline` role owner), so
      # no database password exists anywhere. Prisma rejects an empty host in
      # the authority, hence the dummy `localhost` plus ?host=.
      DATABASE_URL = "postgresql://zipline@localhost/zipline?host=/run/postgresql";
      # OIDC against Zitadel. Registration over OIDC must stay enabled or the
      # handler refuses.
      FEATURES_OAUTH_REGISTRATION = "true";
      # No local login form: the login page goes straight to Zitadel (the
      # SSO cookie answers, so nothing is asked). Break-glass: drop this line
      # and the local form comes back.
      OAUTH_BYPASS_LOCAL_LOGIN = "true";
      OAUTH_OIDC_CLIENT_ID = oidcClientId;
      OAUTH_OIDC_AUTHORIZE_URL = "https://auth.marcpartensky.com/oauth/v2/authorize";
      OAUTH_OIDC_TOKEN_URL = "https://auth.marcpartensky.com/oauth/v2/token";
      OAUTH_OIDC_USERINFO_URL = "https://auth.marcpartensky.com/oidc/v1/userinfo";
      OAUTH_OIDC_END_SESSION_URL = "https://auth.marcpartensky.com/oidc/v1/end_session";
      OAUTH_OIDC_REDIRECT_URI = "https://zip.marcpartensky.com/api/auth/oauth/oidc";
    };

    serviceConfig = {
      ExecStart = "${pkgs.zipline}/bin/zipline";
      EnvironmentFile = config.sops.templates."zipline.env".path;

      User = "zipline";
      Group = "zipline";
      StateDirectory = "zipline";
      WorkingDirectory = stateDir;

      # hardening
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      Restart = "on-failure";
      RestartSec = 3;
    };
  };
}
