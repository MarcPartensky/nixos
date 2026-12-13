# Firefox Accounts (Mozilla Accounts) self-hosted, so the Sync storage of tower
# (services/syncserver) accepts an account that is NOT a Mozilla one.
#
# Why a full FxA server is the only way: the desktop client has no OIDC option.
# Its sign-in is the FxA WebChannel flow against a content server, and the sync
# credentials it uses are HKDF keys derived from the FxA password on the client
# side. The tokenserver only knows how to verify FxA OAuth tokens
# (tokenserver-settings/src/lib.rs has fxa_* fields and nothing else), so "an
# account on my own sync server" can only mean "my own FxA server".
#
# Upstream: https://github.com/jackyzy823/fxa-selfhosting, the maintained
# self-hosting setup. It is a podman-compose project: MySQL 8.4 + Redis + the
# FxA services (auth, oauth, content, profile) from mozilla/fxa-mono, plus an
# nginx routing the four subdomains of `domain` to them. tower runs k3s as its
# only container runtime, so the same compose file is turned into ONE pod at
# every activation (podgen.py): same images, same environment, same mounts.
#
# The compose file is generated at every activation by ytt from the upstream
# template plus a config.yml rendered by sops: it carries three shared secrets
# as environment variables, and a compose file holding them must never reach the
# store.
{
  config,
  lib,
  pkgs,
  ...
}: let
  domain = "fxa.marcpartensky.com";
  port = 8181;
  dataDir = "/var/lib/fxa";
  version = "v1.342.2";

  upstream = pkgs.fetchFromGitHub {
    owner = "jackyzy823";
    repo = "fxa-selfhosting";
    rev = "200626f1e59243536cfa9518e2168ac21b9e2bed";
    hash = "sha256-zZb0HQCjL8b6fDjJgOZJbPWx5nIHU8KB9QtCPCeu2kQ=";
  };

  generate = pkgs.writeShellApplication {
    name = "fxa-generate";
    runtimeInputs = [pkgs.ytt pkgs.yq-go pkgs.python3];
    text = ''
      set -euo pipefail
      dest=${dataDir}
      src=${upstream}
      cfg=/run/secrets/rendered/fxa-config.yml

      rm -rf "$dest/_init"
      cp -r "$src/_init" "$dest/_init"

      ytt -f "$cfg" -f "$src/_init/auth/oauthserver-prod.tmpl.yml" -o json \
        > "$dest/_init/auth/oauthserver-prod.json"
      ytt -f "$cfg" -f "$src/_init/content/contentserver-prod.tmpl.yml" -o json \
        > "$dest/_init/content/contentserver-prod.json"
      ytt -f "$cfg" -f "$src/docker-compose.tmpl.yml" > "$dest/docker-compose.yml"

      # Three removals in the generated compose:
      #  - the bundled python syncserver, because the storage is tower's own
      #    syncstorage-rs (services/syncserver);
      #  - the depends_on blocks, because podman-compose turns them into podman
      #    container dependencies on the one-shot wait/migration containers, and
      #    `up` then waits forever on containers that have already exited
      #    ("container state improper"). Order lives in the pod instead
      #    (sidecar init containers, see podgen.py);
      #  - waitforinfra/waitfordeps, which only existed to serve those
      #    depends_on (and whose image lives on ghcr, a pull that failed here).
      yq -i 'del(.services[].depends_on) | del(.services.syncserver)
             | del(.services.waitforinfra) | del(.services.waitfordeps)' \
        "$dest/docker-compose.yml"

      # nginx ships a default.conf whose server block is included first, so it
      # is the default server: a request whose Host matches none of the four
      # (the Pangolin healthcheck on 127.0.0.1) would get the stock nginx page
      # instead of our /fxa-health route. Mask the file.
      yq -i '.services.nginx.volumes += ["/dev/null:/etc/nginx/conf.d/default.conf:ro"]' \
        "$dest/docker-compose.yml"

      # The auth server advertises the tokenserver URL; it is ours, not a
      # bundled one.
      sed -i "s|https://sync.${domain}/token|https://sync.marcpartensky.com|g" \
        "$dest/docker-compose.yml"

      # nginx: drop the sync vhost and forward the real Host/scheme.
      python3 ${./patch-nginx.py} "$dest/_init/nginx/fxa_nossl.conf.tmpl"

      # The FxA containers run as non-root users: the mounted files must be
      # world-readable.
      chmod 0644 \
        "$dest/_init/auth/oauthserver-prod.json" \
        "$dest/_init/content/contentserver-prod.json" \
        "$dest/_init/nginx/fxa_nossl.conf.tmpl"

      # Everything k3s needs is derived from THIS compose file, so the secrets
      # have exactly one source: the per-service environment (into env files
      # that fxa-apply turns into Secrets) and one Deployment whose containers
      # share the pod network namespace, which keeps the hostnames the services
      # already use (podgen.py).
      yq -o=json '.services' "$dest/docker-compose.yml" > "$dest/services.json"
      rm -rf "$dest/env"
      python3 ${./podgen.py} "$dest/docker-compose.yml" "$dest/services.json" \
        /run/secrets/rendered/fxa "$dest/fxa-deployment.json"
      chmod 0644 "$dest/fxa-deployment.json"
      chmod 0700 /run/secrets/rendered/fxa
    '';
  };

  # fxa-apply turns the compose file into running k3s objects: one Secret per
  # container (the env podgen just extracted) and one Deployment. The ordering
  # that podman-compose could not express is now the pod's own: MySQL and Redis
  # are sidecar init containers, the schema migrations a retried init container
  # (see podgen.py).
  apply = pkgs.writeShellApplication {
    name = "fxa-apply";
    runtimeInputs = [pkgs.coreutils pkgs.findutils pkgs.yq-go pkgs.podman];
    text = ''
      set -euo pipefail
      k3s="${config.services.k3s.package}/bin/k3s"
      manifests=/var/lib/rancher/k3s/server/manifests
      rendered=/run/secrets/rendered/fxa

      # Activation can beat the realisation of the store path this script
      # points at (measured 09/12/2026: bash answered "No such file or
      # directory" for a path that existed a minute later, and the unit died
      # doing nothing). Wait for the binary, then for the API.
      for _ in $(seq 1 60); do
        [ -x "$k3s" ] && break
        sleep 2
      done
      [ -x "$k3s" ] || {
        echo "fxa: k3s introuvable a $k3s" >&2
        exit 1
      }

      for _ in $(seq 1 90); do
        "$k3s" kubectl get --raw /readyz >/dev/null 2>&1 && break
        sleep 2
      done

      # One-time teardown of the compose stack this replaces: it still owns
      # 127.0.0.1:8181, and the pod would never bind. Data lives in bind mounts
      # (mysql_data, public), and the compose file stays generated by
      # fxa-generate, so the rollback is `podman-compose -f
      # ${dataDir}/docker-compose.yml up -d` and nothing else.
      podman ps -a --filter label=io.podman.compose.project=fxa --format '{{.ID}}' |
        xargs -r podman rm -f > /dev/null 2>&1 || true

      "$k3s" kubectl create namespace fxa --dry-run=client -o yaml | "$k3s" kubectl apply -f - > /dev/null

      for f in "$rendered"/*.env; do
        [ -e "$f" ] || continue
        svc=$(basename "$f" .env)
        "$k3s" kubectl -n fxa create secret generic "fxa-$svc-env" \
          --from-env-file="$f" --dry-run=client -o yaml |
          "$k3s" kubectl apply -f - > /dev/null
      done

      # k3s' addon controller applies every file of this directory, and a
      # changed pod template is recreated by the Deployment itself (strategy
      # Recreate: one pod may own the MySQL data directory and the port).
      yq -o=yaml '.' '${dataDir}/fxa-deployment.json' > "$manifests/fxa.yaml"

      # Fail loudly rather than leave a half-started stack in silence.
      if ! "$k3s" kubectl -n fxa rollout status deploy/fxa --timeout=360s; then
        echo "fxa: le Deployment n'est pas pret (kubectl -n fxa describe pod)" >&2
        exit 1
      fi
    '';
  };

in {
  sops.secrets.fxa_authsecret = {
    sopsFile = ../../secrets/fxa.yml;
    key = "authsecret";
  };
  sops.secrets.fxa_flowidkey = {
    sopsFile = ../../secrets/fxa.yml;
    key = "flowidkey";
  };
  sops.secrets.fxa_profile_bearer_token = {
    sopsFile = ../../secrets/fxa.yml;
    key = "profileserver_bearertoken";
  };
  # SMTP submission credentials for Stalwart, the VPS mail server. The FxA auth
  # server needs them to send the signup verification code.
  sops.secrets.fxa_smtp_password = {
    sopsFile = ../../secrets/fxa.yml;
    key = "smtp_password";
  };

  sops.templates."fxa-config.yml" = {
    mode = "0400";
    # A new value for one of the secrets below must restart the unit too.
    restartUnits = [ "fxa.service" ];
    content = ''
      #@data/values
      ---
      persistencepath: ${dataDir}
      fxa_version: "${version}"

      option:
        sync:
          neverexpire: false
        channelserver:
          enable: false
        admin:
          enable: false
          auth: ""
        send:
          enable: false
        notes:
          enable: false
        webext_storagesync:
          enable: false

      domain:
        name: "${domain}"
        content: "www"
        auth: "api"
        oauth: "oauth"
        profile: "profile"
        sync: "sync"

      nginx:
        listener: "127.0.0.1:${toString port}"
        unix_socket: false
        ssl: false

      #! Mail goes out through Stalwart, the VPS mail server: the verification
      #! code of a new account (and password resets, new-device confirmations)
      #! reaches a real inbox instead of a container-local spool that only root
      #! can read. Submission is implicit TLS on 465. Stalwart rejects a sender
      #! that is not the authenticated identity (501 "not allowed to send from
      #! this address"), so the mail comes from marc@ rather than a noreply@.
      mail:
        type: "3rd"
        smtp_host: "mail.vps.marcpartensky.com"
        smtp_port: 465
        smtp_user: "marc"
        smtp_pass: "${config.sops.placeholder.fxa_smtp_password}"
        smtp_secure: "true"
        smtp_sender: "Firefox Accounts <marc@marcpartensky.com>"
        localhelper:
          web: "127.0.0.1:9001"

      oauth:
        clients:

      secrets:
        authsecret: "${config.sops.placeholder.fxa_authsecret}"
        flowidkey: "${config.sops.placeholder.fxa_flowidkey}"
        profileserver_authsecret_bearertoken: "${config.sops.placeholder.fxa_profile_bearer_token}"

      debug:
        auth_server_preverifed: false
        deps_logs: false
        use_syncserver3: false
        keep_compose_file_version_property: false
        db_memory_optimization: false
    '';
  };

  systemd.tmpfiles.rules = [
    "d ${dataDir} 0755 root root -"
    "d ${dataDir}/public 0777 root root -"
  ];

  systemd.services.fxa = {
    description = "Firefox Accounts (self-hosted Mozilla Accounts) for Firefox Sync";
    wantedBy = ["multi-user.target"];
    wants = ["network-online.target" "k3s.service"];
    requires = ["k3s.service"];
    after = ["network-online.target" "sops-nix.service" "k3s.service"];
    # `path` belongs here, not in serviceConfig: systemd has no Path= directive
    # and would silently ignore it.
    # A change in the rendered config (a new secret, the mail setup) must
    # restarts the unit: it rebuilds the compose file and the Deployment at
    # every start.
    restartTriggers = [
      (builtins.hashString "sha256" config.sops.templates."fxa-config.yml".content)
    ];
    path = [pkgs.coreutils pkgs.yq-go pkgs.podman];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      WorkingDirectory = dataDir;
      TimeoutStartSec = "900";
      ExecStartPre = "${generate}/bin/fxa-generate";
      ExecStart = "${apply}/bin/fxa-apply";
    };
  };

  # The four subdomains, all served by the stack's own nginx on 127.0.0.1:8181.
  # The healthcheck probes 127.0.0.1, i.e. the default server of that nginx,
  # through a route patch-nginx.py adds for exactly this purpose. Probing the
  # public name instead would go out to Pangolin and back, and Pangolin answers
  # 503 while it considers the target unhealthy: the resource could never turn
  # healthy again.
  # SSO stays off: this is the login page itself (same role as
  # accounts.firefox.com), and gating it behind Pangolin's SSO would break the
  # FxA flow.
  services.newt.blueprint.proxy-resources = lib.genAttrs
    ["www" "api" "oauth" "profile"]
    (sub: {
      name = "${sub}.${domain}";
      protocol = "http";
      full-domain = "${sub}.${domain}";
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
            path = "/fxa-health";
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
    });

  # The Sync storage must verify tokens issued by THIS FxA server instead of
  # Mozilla's. The tokenserver does NOT fetch the JWKS of the oauth server: it
  # builds its verifier list from these two settings and rejects every token
  # when they are empty (syncserver/src/tokenserver/mod.rs), so the public keys
  # of the oauth server are pinned here. They are the ones it derives from
  # secrets/fxa.yml (`authsecret`), published at
  # https://oauth.<domain>/v1/jwks : re-copy them from there if that secret is
  # ever rotated, otherwise Sync sign-in ends in "invalid-credentials".
  services.firefox-syncserver.settings.tokenserver = {
    fxa_email_domain = "api.${domain}";
    fxa_oauth_server_url = "https://oauth.${domain}/v1";
    fxa_oauth_primary_jwk = {
      kty = "RSA";
      alg = "RS256";
      kid = "20261130-144eccd9";
      use = "sig";
      e = "AQAB";
      n = "5yTHVbJOFWPbfr4B6tNWve6xonW4wWn2exd0bpL54DZIrtQP51JZnARDLx6hG1xpjquEGx2xtik1FBnt01bg64gBESfWEf-_kZyRES3a6YonJ7h4XbFp9to09sFb-AGNBD7H-l2mIfjnlU0pRir0VNXV8Fu7B2OdjaB_PYmHATrEAza0CuYd8Eg0cfxArw0AFeOJ2jPe8bxbLnGUtYQcYZrmHRIJIeG1btQSZhsLea5QTpnB2rMAyHirVAACfgrCFKx4Oet_54R7xUSQOSBG2zHl57ev4j0PJ30-RgIfUV-2b5xySFgNxn5Ej_gPCX7iJzcp0d6qMRCOabRmWpaFHw";
    };
    fxa_oauth_secondary_jwk = {
      kty = "RSA";
      alg = "RS256";
      kid = "20261130-f975a3b0";
      use = "sig";
      e = "AQAB";
      n = "zCVsfMzATPgguVuGTg-oug7lcPJ6KiXEKHuqWu5HxIO8ePlNSkvptsHryZNGTx2XC00_Bt8o8e1HbHIIAMDMPZLISp9caKAKgCd7gTL-HDbufuLiJbdrKxBwdyqDLbEP7pu8p0ZJC_u6SC9e0bNFvIG0asJdLWS6I09TKurZkXWJCaWZ35UyubTGCMAvjYHl7xSvHrfsb6hwF3Yb21DZXS31bvicuZmSyD_lvwukUXKQpIAnnRa6Z-6T1XyFlSFMMeKKkr2ZpCE2LppeWyfD5_s68JdOYN7eERnQTq88XvzChZG5LAcDJqiLLOOraZ5qLginESLifZ-7rlhNBdK65w";
    };
  };
}
