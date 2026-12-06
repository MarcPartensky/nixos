# services/paperclip: Paperclip (github.com/paperclipai/paperclip), the
# self-hosted orchestration app for AI agents -- the one from NetworkChuck's
# video -- on paperclip.marcpartensky.com.
#
# No nixpkgs package (Node + React): the official OCI image is published on
# ghcr.io for linux/amd64 and linux/arm64, so tower only PULLS it. Nothing is
# built here and the app is not part of the system closure.
#
# Chain: Pangolin (paperclip.marcpartensky.com, SSO Zitadel) -> newt (site
# tower) -> 127.0.0.1:9080 (Sablier front, services/sablier) -> 127.0.0.1:3100
# (this container). From the tailnet: https://paperclip (intra proxy, same
# container, same door).
#
# Choices worth knowing:
#
# - Postgres is EXTERNAL (role/database "paperclip" on tower's own server,
#   like every other service here) instead of the embedded one the image ships
#   with: the backup story and the observability are then the same as the rest
#   of the host. DATABASE_URL is what selects the mode, and an empty database
#   gets its migrations on first boot.
#
# - The app LOGS IN WITH ITS OWN PASSWORD (Better Auth); Paperclip has no
#   self-hosted OIDC client (SSO is a Cloud feature). The OIDC leg of the house
#   stack is therefore the Pangolin SSO in front (auth.sso-enabled below), which
#   is what protects the domain before the app sees a request.
#
# - Sablier gates the URL with a DOOR, it does not stop the app: Paperclip
#   schedules agent runs, routines and heartbeats on its own clock, and stopping
#   the container to save RAM would abort the work in flight. Same trade-off,
#   honestly stated, as hermes-webapp: the waiting page saves no RAM here, it
#   keeps a public URL closed unless it was asked for recently. Switching to a
#   real scale-to-zero later means labelling the app container with
#   sablier.enable/sablier.group and pointing the front at 3100 instead.
#
# - MCP: Paperclip exposes its own MCP server at POST /mcp/paperclip (stateless
#   Streamable HTTP) as soon as PAPERCLIP_PUBLIC_URL is set on an authenticated
#   instance. Nothing to deploy: it is part of the app.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.paperclip;

  domain = "paperclip.marcpartensky.com";
  port = 3100;

  # Pinned to the multi-arch INDEX digest of the image published from release
  # v2026.1202.0 (ghcr.io/paperclipai/paperclip). `latest` moves under our feet
  # and paperclip migrates its schema at boot, so a tag alone would couple a
  # restart with whatever was pushed that morning.
  image = "ghcr.io/paperclipai/paperclip@sha256:ab6ee18e02ff5ea985339753dff3c1d5aec0318f1024be8e450d6f5ea71c0c57";

  # uid/gid of the image's "node" user; PAPERCLIP_HOME is bind-mounted from
  # /var/lib/paperclip and the entrypoint chowns its top three levels at boot.
  dataDir = "/var/lib/paperclip";
in
{
  options.services.paperclip = {
    enable = lib.mkEnableOption "Paperclip, the self-hosted agent orchestration app";

    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Extra non-secret environment variables for the container.";
    };
  };

  config = lib.mkIf cfg.enable {
    # ---- secrets ------------------------------------------------------------
    # Flat names (no slash): the rendered env file lands in /run/secrets/rendered
    # and every path stays traversable by the podman unit.
    sops.secrets.paperclip_db_password = {
      key = "paperclip_db_password";
      sopsFile = ../../secrets/paperclip.yml;
      # read by paperclip-db-password.service (User=postgres); the container
      # itself gets the password through the rendered env file below.
      owner = "postgres";
    };

    sops.secrets.paperclip_better_auth_secret = {
      key = "paperclip_better_auth_secret";
      sopsFile = ../../secrets/paperclip.yml;
    };

    sops.secrets.paperclip_tool_action_signing_secret = {
      key = "paperclip_tool_action_signing_secret";
      sopsFile = ../../secrets/paperclip.yml;
    };

    sops.templates."paperclip.env" = {
      content = ''
        TZ=America/New_York
        DATABASE_URL=postgresql://paperclip:${config.sops.placeholder.paperclip_db_password}@127.0.0.1:5432/paperclip
        BETTER_AUTH_SECRET=${config.sops.placeholder.paperclip_better_auth_secret}
        PAPERCLIP_TOOL_ACTION_SIGNING_SECRET=${config.sops.placeholder.paperclip_tool_action_signing_secret}
      '';
    };

    # ---- database -----------------------------------------------------------
    services.postgresql = {
      ensureDatabases = [ "paperclip" ];
      ensureUsers = [
        {
          name = "paperclip";
          ensureDBOwnership = true;
        }
      ];
      authentication = lib.mkOverride 10 ''
        host    paperclip  paperclip  127.0.0.1/32  md5
      '';
    };

    # ensureUsers does not set a password: align the role with the sops secret.
    # The unit refuses to run on an unreadable/empty secret, otherwise psql gets
    # an empty password and CLEARS the role's password (see reactive-resume).
    systemd.services.paperclip-db-password = {
      description = "Aligns the postgres role password of paperclip with the sops secret";
      wantedBy = [ "multi-user.target" ];
      before = [ "podman-paperclip.service" ];
      requiredBy = [ "podman-paperclip.service" ];
      after = [ "postgresql.service" ];
      requires = [ "postgresql.service" ];
      serviceConfig = {
        Type = "oneshot";
        User = "postgres";
        RemainAfterExit = true;
      };
      script = ''
        secret=${config.sops.secrets.paperclip_db_password.path}
        if [ ! -r "$secret" ]; then
          echo "paperclip: secret $secret unreadable (sops not placed yet), leaving the password untouched" >&2
          exit 1
        fi
        pw="$(cat "$secret")"
        if [ -z "$pw" ]; then
          echo "paperclip: empty secret, leaving the password untouched" >&2
          exit 1
        fi
        PSQL=${config.services.postgresql.package}/bin/psql
        # ensureDatabases/ensureUsers are applied by postgresql-setup, which only
        # runs when Postgres STARTS. On the very switch that declares this
        # service, Postgres is already up, so the role and the database still do
        # not exist (measured 05/12/2026: "role paperclip does not exist").
        # Idempotent bootstrap; the declarative declaration above stays the
        # source of truth and makes these two no-ops afterwards.
        if [ "$($PSQL -tAc "SELECT 1 FROM pg_roles WHERE rolname = 'paperclip'")" != "1" ]; then
          $PSQL -v ON_ERROR_STOP=1 -c "CREATE ROLE paperclip LOGIN"
        fi
        if [ "$($PSQL -tAc "SELECT 1 FROM pg_database WHERE datname = 'paperclip'")" != "1" ]; then
          ${config.services.postgresql.package}/bin/createdb --owner=paperclip paperclip
        fi
        $PSQL -v pw="$pw" <<'SQL'
        ALTER ROLE "paperclip" WITH PASSWORD :'pw';
        SQL
        # Paperclip's migrations create pg_trgm and fuzzystrmatch. They are
        # "trusted" extensions, but creating them needs CREATE on the database
        # and a clean, explicit place to fail: here, not in the boot of the app.
        $PSQL -d paperclip -v ON_ERROR_STOP=1 <<'SQL'
        CREATE EXTENSION IF NOT EXISTS pg_trgm;
        CREATE EXTENSION IF NOT EXISTS fuzzystrmatch;
        SQL
      '';
    };

    # ---- container ----------------------------------------------------------
    # PAPERCLIP_HOME: the encrypted secrets master key, the uploaded assets and
    # the agent workspaces live here and nowhere else. A rebuild never touches it.
    systemd.tmpfiles.rules = [
      "d ${dataDir} 0750 1000 1000 -"
    ];

    virtualisation.podman = {
      enable = lib.mkDefault true;
      dockerCompat = lib.mkDefault true;
      defaultNetwork.settings.dns_enabled = lib.mkDefault true;
    };
    virtualisation.oci-containers.backend = "podman";

    virtualisation.oci-containers.containers.paperclip = {
      inherit image;
      environmentFiles = [ config.sops.templates."paperclip.env".path ];
      environment = {
        # loopback bind: the container is on --network=host, so the app is
        # reachable by newt/Traefik and by nothing else (no LAN, no tailnet).
        HOST = "127.0.0.1";
        PORT = toString port;
        PAPERCLIP_HOME = "/paperclip";
        PAPERCLIP_DEPLOYMENT_MODE = "authenticated";
        PAPERCLIP_DEPLOYMENT_EXPOSURE = "private";
        # Source of truth for the auth callbacks, the bootstrap invite URL and
        # the hostname allowlist, and what turns the MCP endpoint on.
        PAPERCLIP_PUBLIC_URL = "https://${domain}";
        # The app REJECTS any request whose Host is not listed (403, measured
        # 05/12/2026 on the tailnet name). The intra proxy sends the short name
        # as Host, and the same name also answers as <name>.intra.<domain>.
        PAPERCLIP_ALLOWED_HOSTNAMES = lib.concatStringsSep "," [
          domain
          "paperclip"
          "paperclip.intra.marcpartensky.com"
        ];
        # Two loopback proxies in front (newt -> Traefik on 9080 -> this app):
        # "loopback" trusts every hop that arrives from 127.0.0.1, which is
        # exactly the chain, so req.ip is the real client and Better Auth sees
        # https. "1" would stop at Traefik and report 127.0.0.1 as the client.
        TRUST_PROXY = "loopback";
      } // cfg.environment;
      volumes = [ "${dataDir}:/paperclip" ];
      extraOptions = [
        "--network=host"
        "--log-driver=journald"
        # Guard rail: the agent runners are children of this container, a runaway
        # one must not take the whole host down (tower has ~28 GiB available).
        "--memory=8g"
        # No --health-cmd on purpose: podman runs each probe in a transient
        # systemd unit, and a probe that fails while the container is still
        # "starting" leaves a FAILED unit behind that system-health-guard reports
        # to Matrix on every restart (measured 05/12/2026, twice per switch).
        # The app's own /api/health is what the door and the operator read.
      ];
      # MCP and the UI both answer on the same port; nothing else to publish.
      autoStart = true;
    };

    # First start pulls the image (2-3 GiB) AND runs the migrations of an empty
    # database: the default 90 s start timeout would kill the unit mid-pull, and
    # conmon reports the failure only after the fact. mkForce because
    # oci-containers SETS TimeoutStartSec = 0 itself (a second plain definition
    # is a conflict, measured on the first switch of 05/12/2026).
    systemd.services.podman-paperclip.serviceConfig.TimeoutStartSec = lib.mkForce "20min";

    # ---- sablier door -------------------------------------------------------
    services.sablier.enable = lib.mkDefault true;

    # The door, not the app: see the header. A container Sablier starts and
    # stops must PERSIST while stopped, hence `podman create` (never
    # oci-containers, which runs --rm and would empty the group).
    systemd.services.paperclip-door = {
      description = "Sablier door container of Paperclip (created, never run by systemd)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" "podman.service" ];
      path = [ pkgs.podman ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -eu
        podman pull --quiet docker.io/library/alpine:3.22 ||
          echo "paperclip-door: image pull failed, keeping the local copy"
        podman rm --force paperclip-door >/dev/null 2>&1 || true
        podman create \
          --name paperclip-door \
          --log-driver=journald \
          --health-cmd=true \
          --health-interval=10s \
          --label sablier.enable=true \
          --label sablier.group=paperclip \
          docker.io/library/alpine:3.22 \
          sleep infinity
      '';
    };

    # Sablier learns its groups at startup from the containers that are RUNNING:
    # a door that is merely Created is invisible, the group never exists and the
    # front answers the JSON 404 "group paperclip not found". Priming the door
    # right before Sablier's scan fixes it; Sablier's own autostop closes it.
    systemd.services.sablier.serviceConfig.ExecStartPre = [
      "+${pkgs.writeShellScript "sablier-door-priming-paperclip" ''
        set -eu
        ${pkgs.podman}/bin/podman start paperclip-door >/dev/null 2>&1 || true
      ''}"
    ];
    systemd.services.sablier.after = [ "paperclip-door.service" ];
    systemd.services.sablier.wants = [ "paperclip-door.service" ];

    # A `podman rm`/`podman prune` removes the door while its oneshot still says
    # "active (exited)": systemd then never recreates it.
    systemd.services.paperclip-door-ensure = {
      description = "Recreate the Paperclip Sablier door if it disappeared";
      after = [ "podman.socket" ];
      path = [ pkgs.podman pkgs.systemd ];
      serviceConfig.Type = "oneshot";
      script = ''
        podman container exists paperclip-door || systemctl restart paperclip-door.service
      '';
    };

    systemd.timers.paperclip-door-ensure = {
      description = "Guard the existence of the Paperclip Sablier door";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = "2min";
      };
    };

    # `paperclip` is the modules/intra-hosts.nix name of this service (-> 3100).
    services.sablier.frontedServices.paperclip = {
      group = "paperclip";
      displayName = "Paperclip";
      publicHost = domain;
    };

    # ---- Pangolin -----------------------------------------------------------
    # Target = the Sablier front, not the container: it serves the waiting page,
    # opens the door, then proxies to 127.0.0.1:3100. Healthcheck on /ping, which
    # Traefik answers before any router, so the probe does NOT wake the door.
    services.newt.blueprint.proxy-resources.paperclip = {
      name = "paperclip";
      protocol = "http";
      full-domain = domain;
      auth.sso-enabled = true;
      targets = [
        {
          hostname = "127.0.0.1";
          port = 9080;
          method = "http";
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

    assertions = [
      {
        assertion = !(lib.elem port config.networking.firewall.allowedTCPPorts);
        message = "paperclip: port ${toString port} must not be open in the firewall (exposure only via Pangolin/newt).";
      }
    ];
  };
}
