# Firefox Sync storage (syncstorage-rs: the storage itself + the tokenserver)
# for marc's LibreWolf / Firefox clients, as a k3s pod behind a Sablier door.
#
# Authentication is the self-hosted Firefox Accounts server (services/fxa): the
# client signs in there, the tokenserver verifies the OAuth token it receives
# against that server's JWKS (pinned below, the tokenserver never fetches it)
# and hands back a node URL pointing here, so the DATA (bookmarks, history,
# passwords, tabs, add-ons) lives on tower. Client prefs that have to point at
# these servers:
#   identity.sync.tokenserver.uri      = https://sync.marcpartensky.com/1.0/sync/1.5
#   identity.fxaccounts.remote.root    = https://www.fxa.marcpartensky.com/
#
# Why a pod and not the nixpkgs module any more: the packaged 0.21.1 only
# speaks MySQL/MariaDB and needs the systemd unit plus a second database
# engine on tower. The upstream image tracks the current release (0.26.0 in
# December 2026) and ships a Postgres build: ONE database, the host's own
# PostgreSQL (services/postgres), shared by syncstorage and the tokenserver,
# which is the documented Postgres layout. The image is pulled once into
# containerd (see the pinned digest below); the manifest is the source of
# truth afterwards, like services/miam.
#
# NO TELEMETRY: SYNC_SYNCSTORAGE__GLEAN_ENABLED defaults to true upstream and
# is forced to false here. Tokenserver-side, FXA_WEBHOOK_ENABLED also defaults
# to false and stays there.
#
# Exposure: the public name sync.marcpartensky.com is kept (the client prefs
# above already point at it, and the tokenserver hands it out as the node
# URL), but the door is now Sablier instead of a direct Pangolin target: newt
# proxies to the Sablier FRONT (9080), the front wakes this pod, 30 min of
# silence puts it back to 0. Same intranet twin: sync.intra.marcpartensky.com
# (modules/intra-hosts.nix targets the same front port). The pod itself binds
# 127.0.0.1:9190 through the host network, so it reaches Postgres exactly like
# the other pods. SSO stays disabled on the public resource: the sync client
# is not a browser navigation (a forward-auth redirect would break it), every
# endpoint is authenticated by the Mozilla OAuth token (/1.0/sync/1.5) or by
# the token the tokenserver hands out (/1.5/<uid>/...), and the service
# exposes no UI. The healthcheck probes /ping on the front, which Traefik
# answers before any router: a probe on the pod would wake it every 30 s and
# the scale-to-zero would never hold.
#
# FIRST WAKE FROM A SYNC CLIENT: the Sablier middleware answers the request
# that wakes the pod with its waiting page (HTML). A sync client cannot parse
# it and will report an error on that first attempt, then retry once the pod
# is up and succeed. Nothing to configure for that; it is the known price of
# scale-to-zero on a non-browser protocol.
{
  config,
  lib,
  pkgs,
  ...
}: let
  domain = "sync.marcpartensky.com";
  # Host port the pod binds (hostNetwork). The intra twin and the Sablier
  # target both point at the front (9080), never at this port.
  port = 9190;

  # Upstream image, pinned by digest: the `latest` tag of 18/12/2026 (the
  # binary reports 0.26.0), newer than the last numbered release 0.22.3
  # (April 2026). Digest = the amd64 manifest of the multi-arch index, the
  # config the podman pull here landed on below. To bump: pull the new
  # digest, import it (k3s ctr images import), then update this pin.
  image = "ghcr.io/mozilla-services/syncstorage-rs/syncserver-postgres@sha256:d8acbbf9c2f56f3ee524b75911720491b27e37ffcf16c32be04286dd741631b0";
in {
  # ---- secrets -------------------------------------------------------------
  # Same long-lived secrets as the MariaDB setup (master_secret,
  # fxa_metrics_hash_secret in secrets/firefox-sync.yml): reusing them keeps
  # Hawk keys derived from existing tokens valid across the migration. The
  # Postgres password lives in its own file (secrets/firefox-sync-pg.yml) so
  # the historical file is never rewritten.
  sops.secrets.firefox_sync_master_secret = {
    sopsFile = ../../secrets/firefox-sync.yml;
    key = "master_secret";
  };
  sops.secrets.firefox_sync_fxa_metrics_hash_secret = {
    sopsFile = ../../secrets/firefox-sync.yml;
    key = "fxa_metrics_hash_secret";
  };
  sops.secrets.firefox_sync_pg_db_password = {
    sopsFile = ../../secrets/firefox-sync-pg.yml;
    key = "db_password";
    # read by syncserver-db-password.service (User=postgres); the container
    # itself gets the password through the rendered env file below.
    owner = "postgres";
  };

  # The pod reads its whole configuration from the environment. The DSN is
  # cleartext on purpose: the Rust driver (Diesel) rejects every `ssl*`
  # parameter in the URL (measured: "invalid connection string"), so the
  # loopback leg is the named cleartext trust exception declared in
  # services/postgres (host syncserver ... trust), same regime as the other
  # NoTls pods. The password stays in the DSN so the exception can be
  # tightened to scram later without touching this file's shape.
  sops.templates."firefox-sync.env" = {
    mode = "0400";
    content = ''
      SYNC_MASTER_SECRET=${config.sops.placeholder.firefox_sync_master_secret}
      SYNC_TOKENSERVER__FXA_METRICS_HASH_SECRET=${config.sops.placeholder.firefox_sync_fxa_metrics_hash_secret}
      SYNC_SYNCSTORAGE__DATABASE_URL=postgres://syncserver:***@127.0.0.1:5432/syncserver
      SYNC_TOKENSERVER__DATABASE_URL=postgres://syncserver:***@127.0.0.1:5432/syncserver
    '';
  };

  # ---- database ------------------------------------------------------------
  # Declarative declaration (source of truth after the first switch); the
  # oneshot below bootstraps the same objects on the very switch that
  # declares them, because ensureUsers only runs when Postgres STARTS and it
  # is already up (measured 05/12/2026 on paperclip).
  services.postgresql = {
    ensureDatabases = ["syncserver"];
    ensureUsers = [
      {
        name = "syncserver";
        ensureDBOwnership = true;
      }
    ];
    # The named cleartext loopback exception for this role. It must sort
    # BEFORE the generic `hostssl all` line of services/postgres, hence the
    # same mkOverride 10 priority: module merge order puts this file's
    # fragment after postgres/default.nix's within the same priority (later
    # fragments win position), which is how paperclip's scram line already
    # works. First match wins in pg_hba.
    authentication = lib.mkOverride 10 ''
      host syncserver syncserver 127.0.0.1/32 trust
    '';
  };

  # Aligns the role password with the sops secret. Refuses to run on an
  # unreadable/empty secret: psql with an empty password CLEARS the role's
  # password instead of failing.
  systemd.services.syncserver-db-password = {
    description = "Aligns the postgres role password of syncserver with the sops secret";
    wantedBy = ["multi-user.target"];
    before = ["k3s-app-syncserver.service"];
    requiredBy = ["k3s-app-syncserver.service"];
    after = ["postgresql.service"];
    requires = ["postgresql.service"];
    serviceConfig = {
      Type = "oneshot";
      User = "postgres";
      RemainAfterExit = true;
    };
    script = ''
      secret=${config.sops.secrets.firefox_sync_pg_db_password.path}
      if [ ! -r "$secret" ]; then
        echo "syncserver: secret $secret unreadable (sops not placed yet), leaving the password untouched" >&2
        exit 1
      fi
      pw="$(cat "$secret")"
      if [ -z "$pw" ]; then
        echo "syncserver: empty secret, leaving the password untouched" >&2
        exit 1
      fi
      PSQL=${config.services.postgresql.package}/bin/psql
      if [ "$($PSQL -tAc "SELECT 1 FROM pg_roles WHERE rolname = 'syncserver'")" != "1" ]; then
        $PSQL -v ON_ERROR_STOP=1 -c "CREATE ROLE syncserver LOGIN"
      fi
      if [ "$($PSQL -tAc "SELECT 1 FROM pg_database WHERE datname = 'syncserver'")" != "1" ]; then
        ${config.services.postgresql.package}/bin/createdb --owner=syncserver syncserver
      fi
      $PSQL -v pw="$pw" <<'SQL'
      ALTER ROLE "syncserver" WITH PASSWORD :'pw';
      SQL
    '';
  };

  # ---- pod -----------------------------------------------------------------
  services.k3sApps.syncserver = {
    inherit image;
    envFiles = [config.sops.templates."firefox-sync.env".path];
    # hostNetwork (the default): the app binds 127.0.0.1:9190 itself and
    # reaches Postgres on 127.0.0.1:5432, exactly like the --network=host
    # container validated here before the migration.
    env = {
      # Loopback bind: reachable by the Sablier front and by nothing else.
      SYNC_HOST = "127.0.0.1";
      SYNC_PORT = toString port;
      # The whole point of the migration: no Glean telemetry.
      SYNC_SYNCSTORAGE__GLEAN_ENABLED = "false";
      SYNC_TOKENSERVER__ENABLED = "true";
      # Postgres layout: ONE database shared by syncstorage and tokenserver.
      SYNC_TOKENSERVER__NODE_TYPE = "postgres";
      SYNC_TOKENSERVER__RUN_MIGRATIONS = "true";
      # The tokenserver hands this URL to the clients as their api_endpoint:
      # it must be the address THEY reach (the public name over https).
      SYNC_TOKENSERVER__INIT_NODE_URL = "https://${domain}";
      # Accounts allowed before the tokenserver refuses new ones.
      SYNC_TOKENSERVER__INIT_NODE_CAPACITY = "10";
      SYNC_TOKENSERVER__TOKEN_DURATION = "3600";
      SYNC_TOKENSERVER__FXA_EMAIL_DOMAIN = "api.fxa.marcpartensky.com";
      SYNC_TOKENSERVER__FXA_OAUTH_SERVER_URL = "https://oauth.fxa.marcpartensky.com/v1";
      # The tokenserver does NOT fetch the JWKS of the oauth server: it
      # builds its verifier list from these two JWKs and rejects every token
      # when they are empty, so the public keys of the FxA server are pinned
      # here. They are the ones it derives from secrets/fxa.yml
      # (`authsecret`), published at https://oauth.fxa.marcpartensky.com/v1/jwks
      # (kids 20261221-*, re-copied from the live JWKS on 22/12/2026, verified
      # byte-identical then): re-copy them from there if that secret is ever
      # rotated, otherwise Sync sign-in ends in "invalid-credentials". The
      # previous MariaDB setup still pins the older 20261130-* pair in
      # services/fxa/default.nix; this pod supersedes it.
      SYNC_TOKENSERVER__FXA_OAUTH_PRIMARY_JWK__KTY = "RSA";
      SYNC_TOKENSERVER__FXA_OAUTH_PRIMARY_JWK__ALG = "RS256";
      SYNC_TOKENSERVER__FXA_OAUTH_PRIMARY_JWK__KID = "20261221-409295db";
      SYNC_TOKENSERVER__FXA_OAUTH_PRIMARY_JWK__USE = "sig";
      SYNC_TOKENSERVER__FXA_OAUTH_PRIMARY_JWK__E = "AQAB";
      SYNC_TOKENSERVER__FXA_OAUTH_PRIMARY_JWK__N = "t5sDk5SG7wzSgTJwzn5juNJDcZeg5ZWtDEe1GychCFgTyHxhI6FJWieuBDTi9zIV3zp-VNlIjTTza7GkiYiTnJY_jDrhldCK2tU1Ivm3YrAdg4nDIsvUrhg9u7dglO00199V0IuHRhWkCeaCmRG3psUEJgmMxjMjkmsYtpKVmCFJAymq6wU0SEqMI3cAQw-CUPN_pJyeII_ym32X4ib50MdCl_stfKB1xPe90mTUV5Ov5vW4YOqwYe8mQODdk1hPnxZEQYZa-JFwyXUDZ221newq3IcdybmITOeB51QxLl774fQzpRJF1VM-0HZs5No3e5ODmuQrocePtOgHTyXXdQ";
      SYNC_TOKENSERVER__FXA_OAUTH_PRIMARY_JWK__FXA_CREATED_AT = "1797883200";
      SYNC_TOKENSERVER__FXA_OAUTH_SECONDARY_JWK__KTY = "RSA";
      SYNC_TOKENSERVER__FXA_OAUTH_SECONDARY_JWK__ALG = "RS256";
      SYNC_TOKENSERVER__FXA_OAUTH_SECONDARY_JWK__KID = "20261221-ff38e05e";
      SYNC_TOKENSERVER__FXA_OAUTH_SECONDARY_JWK__USE = "sig";
      SYNC_TOKENSERVER__FXA_OAUTH_SECONDARY_JWK__E = "AQAB";
      SYNC_TOKENSERVER__FXA_OAUTH_SECONDARY_JWK__N = "kZQ_V7OVimFI9aJbVjT-cL3-G3S1pRBwZ48_nlB7eExgqhM_W_BltFP1LAsk2INFQyYn8jh2LxiLYgxGjnvLYrHJ5nI1I4rkUIkIRJvZ2i-Q0qOFT_K7NC_PlnTo_I0EbR1gkJVcvKtIx34uMWP1AijL_s2dOcYfw5Az-UNBo0LN360R00jY2e-NFuBAli9nU_AsTJXRmx68q8lGe-rGD8MXZHObu0gC86871cEBbmAvdGGXmPQX8moHkbwsk739lNZVgFDwdrFNLy04Z0sdLW7QjLmOreZmjVS5MoRCfQ3Fl04Ka4Zf1VRFMJrz73Qm-63btz69tgk4sA8MZVRfXQ";
      SYNC_TOKENSERVER__FXA_OAUTH_SECONDARY_JWK__FXA_CREATED_AT = "1797883200";
    };
    # The image runs as app:app; the app needs no writable path (all state is
    # in Postgres), so the rootfs stays writable only because the image has
    # no reason to write: no tmpfs declared, no volumes.
    readinessHttpGet = {
      path = "/__heartbeat__";
      port = port;
      # Mandatory on a hostNetwork pod binding loopback (see k3s-apps):
      # without it the kubelet dials the node IP and the pod never readies.
      host = "127.0.0.1";
    };
    # The server is small and mostly idle (it sleeps behind Sablier); 512 MiB
    # is far above the measured regime and far below paperclip's 8 GiB.
    limits.memory = "512Mi";
    after = ["postgresql.service" "syncserver-db-password.service"];
    # ON DEMAND (services/sablier, kubernetes provider): the labels are what
    # the daemon watches, `auto-stop-on-startup` puts the pod back to 0 after
    # a boot or a daemon restart. Deliberately no `replicas = 0` here: the k3s
    # addon controller re-applies this manifest and would kill the pod
    # mid-session.
    labels = {
      "sablierapp.dev/enable" = "true";
      "sablierapp.dev/group" = "sync";
    };
  };

  # ---- Sablier door ---------------------------------------------------------
  # Group `sync` (the Deployment label above), target = the loopback port the
  # pod binds while it runs. 30 min of silence, then back to 0: a sync is a
  # burst of small requests every few minutes while a browser is open, so the
  # pod stays up through a session and goes away overnight. The FxA server it
  # verifies tokens against is NEVER scaled (services/fxa carries no such
  # labels): scaling it would break every other FxA flow, and the tokenserver
  # only needs it at token issuance.
  services.sablier.enable = lib.mkDefault true;
  services.sablier.kubernetesFrontedServices.sync = {
    displayName = "Firefox Sync";
    publicHost = domain;
    intraName = "sync";
    target = "http://127.0.0.1:${toString port}";
    sessionDuration = "30m";
  };

  # ---- Pangolin -------------------------------------------------------------
  # Target = the Sablier front (9080), not the pod: the front serves the
  # waiting page, wakes the pod, then proxies to 127.0.0.1:9190. Healthcheck
  # on /ping on the front, answered before any router, so the probe does NOT
  # wake the pod. SSO disabled on purpose (see the header).
  services.newt.blueprint.proxy-resources.firefox-sync = {
    name = "firefox-sync";
    protocol = "http";
    full-domain = domain;
    auth.sso-enabled = false;
    targets = [
      {
        hostname = "127.0.0.1";
        port = config.services.sablier.front.port;
        method = "http";
        healthcheck = {
          enabled = true;
          hostname = "127.0.0.1";
          port = config.services.sablier.front.port;
          path = "/ping";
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
      message = "syncserver: port ${toString port} must not be open in the firewall (exposure only via Sablier front and Pangolin).";
    }
  ];
}
