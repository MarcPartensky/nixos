# services/reactive-resume/default.nix
# Reactive Resume (github.com/AmruthPillai/Reactive-Resume) on cv.marcpartensky.com.
#
# Inspired by marc's personal docker-compose (github.com/marcpartensky/docker,
# services/resume/compose.yml), but simplified for the current version of
# the image (>= v5.1): since v5.1 the PDF is generated on the browser side
# (@react-pdf/renderer), so no more "printer" container (browserless/chrome)
# nor PRINTER_*/BROWSERLESS_*. S3 storage (Minio in the old setup) is
# optional since the same version: if the S3_* are empty the app stores the
# uploads locally (/app/data) -- we keep that to avoid deploying Minio.
#
# No nixpkgs package for this app (Node/NestJS): OCI container via podman
# (virtualisation.oci-containers, cf. services/chhoto for the same pattern).
# --network=host (instead of a mapped port) because the app must talk to Postgres on
# 127.0.0.1:5432 like a native service -- same loopback convention as the
# rest of tower, the firewall stays closed on this port (assertion at the bottom).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # Zitadel: project "Reactive Resume" (402715264698810668, projectRoleCheck),
  # role "cv", OIDC web app created on 06/12/2026 with the management API. The
  # client id is stable, the secret lives in secrets/reactive-resume-oidc.yml.
  oidcClientId = "402715265286078764";
in {
  sops.secrets."reactive-resume/db_password" = {
    key = "reactive_resume_db_password";
    sopsFile = ../../secrets/reactive-resume.yml;
    # read by reactive-resume-db-password.service (User=postgres); the app
    # itself reads the password via the sops template below, not this file.
    owner = "postgres";
  };

  sops.secrets."reactive-resume/auth_secret" = {
    key = "reactive_resume_auth_secret";
    sopsFile = ../../secrets/reactive-resume.yml;
  };

  # Dedicated file: written from tower with the PUBLIC age key alone (same rule
  # as secrets/zipline.yml), the historical reactive-resume.yml can only be
  # re-encrypted by a host holding the private key.
  sops.secrets.reactive_resume_oidc_client_secret = {
    sopsFile = ../../secrets/reactive-resume-oidc.yml;
    key = "oidc_client_secret";
  };

  sops.templates."reactive-resume.env" = {
    content = ''
      TZ=America/New_York
      APP_URL=https://cv.marcpartensky.com
      PORT=8098
      DATABASE_URL=postgresql://reactive-resume:${config.sops.placeholder."reactive-resume/db_password"}@127.0.0.1:5432/reactive-resume
      AUTH_SECRET=${config.sops.placeholder."reactive-resume/auth_secret"}
      # Zitadel OIDC (project "Reactive Resume", role "cv"). The redirect URI
      # registered on the app is
      # https://cv.marcpartensky.com/api/auth/callback/custom (path moved in
      # 5.2.8; the deployed tag v5.2 points at 5.2.9).
      OAUTH_PROVIDER_NAME=Zitadel
      OAUTH_CLIENT_ID=${oidcClientId}
      OAUTH_CLIENT_SECRET=${config.sops.placeholder.reactive_resume_oidc_client_secret}
      OAUTH_DISCOVERY_URL=https://auth.marcpartensky.com/.well-known/openid-configuration
      OAUTH_SCOPES=openid profile email
      # Sign-in is Zitadel only: the project role "cv" is required at the IdP
      # (projectRoleCheck), and no local account exists on this instance.
      # Signups stay open ONLY so the first SSO login can create the account;
      # switch to true once marc's account exists.
      FLAG_DISABLE_EMAIL_AUTH=true
      FLAG_DISABLE_SIGNUPS=false
    '';
  };

  services.postgresql = {
    ensureDatabases = ["reactive-resume"];
    ensureUsers = [
      {
        name = "reactive-resume";
        ensureDBOwnership = true;
      }
    ];
    # types.lines: concatenates with the rules of the other modules (postgres,
    # vaultwarden, gitea...) instead of replacing them. Same mkOverride 10 as
    # vaultwarden, pattern verified working (cf skill marc-nixos-config).
    authentication = lib.mkOverride 10 ''
      host    reactive-resume  reactive-resume  127.0.0.1/32   scram-sha-256
    '';
  };

  # Aligns the postgres role password with the sops secret used by
  # DATABASE_URL (ensureUsers does not set a password). Same pattern as
  # vaultwarden-db-password.
  #
  # PITFALL EXPERIENCED (11/11/2026, 00:24): this unit can start BEFORE sops-nix
  # has placed the secret file with its owner. The `cat` then exited
  # with "Permission denied", psql received an EMPTY password and answered
  # "empty string is not a valid password, clearing password": the role
  # lost its password, the app went into a restart loop
  # (204 restarts in 4 h) on "password authentication failed". The script
  # therefore now refuses to run if the secret is not readable.
  systemd.services.reactive-resume-db-password = {
    description = "Aligns the postgres role password of reactive-resume with the sops secret";
    wantedBy = ["multi-user.target"];
    before = ["reactive-resume.service"];
    requiredBy = ["reactive-resume.service"];
    after = ["postgresql.service"];
    requires = ["postgresql.service"];
    serviceConfig = {
      Type = "oneshot";
      User = "postgres";
      RemainAfterExit = true;
    };
    script = ''
      secret=${config.sops.secrets."reactive-resume/db_password".path}
      if [ ! -r "$secret" ]; then
        echo "reactive-resume: secret $secret unreadable (sops not placed yet), leaving the password untouched" >&2
        exit 1
      fi
      pw="$(cat "$secret")"
      if [ -z "$pw" ]; then
        echo "reactive-resume: empty secret, leaving the password untouched" >&2
        exit 1
      fi
      ${config.services.postgresql.package}/bin/psql -v pw="$pw" <<'SQL'
      ALTER ROLE "reactive-resume" WITH PASSWORD :'pw';
      SQL
    '';
  };

  # Local uploads (no S3/Minio). uid/gid 1000 = user "node" of the official
  # image amruthpillai/reactive-resume.
  systemd.tmpfiles.rules = [
    "d /var/lib/reactive-resume 0750 1000 1000 -"
    "d /var/lib/reactive-resume/data 0750 1000 1000 -"
  ];

  virtualisation.podman = {
    enable = true;
    dockerCompat = true;
    defaultNetwork.settings.dns_enabled = true;
  };

  virtualisation.oci-containers.backend = "podman";

  # A container Sablier starts and stops must PERSIST while stopped: the
  # oci-containers module runs `podman run --rm`, so a Sablier stop destroyed the
  # container, emptied the group and the front answered the JSON error "group
  # reactive-resume not found" (measured 05/12/2026). Plain `podman create`,
  # idempotent, at boot and at every switch; Sablier owns start/stop.
  #
  # The `reactive-resume.env-hash` label makes the unit text depend on the
  # rendered env file, so adding or removing a variable RECREATES the container
  # at the next switch. Without it systemd saw an identical unit and kept the
  # old container with its old environment (measured 06/12/2026: the new
  # OAUTH_* variables were in the rendered file but absent from the process).
  # Caveat: the hash covers the variable NAMES and placeholder tokens, not a
  # rotated secret value (sops substitutes the value at activation).
  systemd.services.reactive-resume = {
    description = "Reactive Resume container (created, never run by systemd)";
    wantedBy = ["multi-user.target"];
    wants = ["network-online.target"];
    after = [
      "network-online.target"
      "podman.service"
      "postgresql.service"
      "reactive-resume-db-password.service"
      "sops-install-secrets.service"
    ];
    # NO `requires` on sops-install-secrets: that unit is skipped by its own
    # conditions once the secrets are rendered, and a skipped required unit
    # makes systemd skip this one too (measured 05/12/2026: the unit was never
    # started by the switch, ConditionResult=no, no journal entry). Ordering is
    # enough: the rendered env file is there before multi-user.target.
    requires = ["reactive-resume-db-password.service"];
    path = [pkgs.podman];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -eu
      image=docker.io/amruthpillai/reactive-resume:v5.2
      podman pull --quiet "$image" ||
        echo "reactive-resume: image pull failed, keeping the local copy"
      podman rm --force reactive-resume >/dev/null 2>&1 || true
      podman create \
        --name reactive-resume \
        --log-driver=journald \
        --network=host \
        --env-file ${config.sops.templates."reactive-resume.env".path} \
        --volume /var/lib/reactive-resume/data:/app/data \
        --label sablier.enable=true \
        --label sablier.group=reactive-resume \
        --label reactive-resume.env-hash=${builtins.substring 0 16 (builtins.hashString "sha256" config.sops.templates."reactive-resume.env".content)} \
        --health-cmd 'node -e "fetch(\"http://127.0.0.1:8098/api/health\").then((r) => { if (!r.ok) process.exit(1); }).catch(() => process.exit(1));"' \
        --health-interval=30s \
        --health-timeout=10s \
        --health-retries=3 \
        "$image"
    '';
  };

  # Sablier front (services/sablier): the tailnet name (cv) and the public name
  # (cv.marcpartensky.com) both end on the intra proxy, which wakes the
  # container before forwarding. `group` is the sablier.group of the container.
  services.sablier.frontedServices.cv = {
    group = "reactive-resume";
    displayName = "CV (Reactive Resume)";
    publicHost = "cv.marcpartensky.com";
  };

  # Public Pangolin resource: schema `proxy-resources` + `protocol`
  # (the one that actually works on this controller, cf gitea/jellyfin).
  # Pangolin SSO is OFF: the app authenticates by itself through Zitadel
  # (OAUTH_* above), so there is ONE login screen and no double login -- same
  # choice as gitea/zipline/immich. The Zitadel project role "cv" is the gate.
  services.newt.blueprint.proxy-resources.reactive-resume = {
    name = "reactive-resume";
    protocol = "http";
    full-domain = "cv.marcpartensky.com";
    auth.sso-enabled = false;
    targets = [
      {
        hostname = "127.0.0.1";
        # The Sablier front (services/sablier), not the container port: it
        # serves the waiting page, starts the container, then proxies the
        # request to it. 8098 is only listening while the container runs.
        port = 9080;
        method = "http";
        # Healthcheck ON, on the Traefik ping of the Sablier front (/ping is
        # answered by Traefik itself, outside every router, so the probe does
        # NOT wake the container). It must be enabled: a target with a disabled
        # healthcheck and a stale "unhealthy" state is dropped from the server
        # list ("no available server", measured 05/12/2026). A stopped container
        # stays the expected state here.
        healthcheck = {
          enabled = true;
          hostname = "127.0.0.1";
          port = 9080;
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

  # Guard rail: never a port open on the LAN (--network=host exposes 8098 on
  # all the host interfaces, only the firewall protects from direct LAN).
  assertions = [
    {
      assertion = !(lib.elem 8098 config.networking.firewall.allowedTCPPorts);
      message = "reactive-resume: port 8098 must not be open on the firewall (exposure only via Pangolin/newt).";
    }
  ];
}
