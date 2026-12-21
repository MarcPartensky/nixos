# services/paperclip: Paperclip (github.com/paperclipai/paperclip), the
# self-hosted orchestration app for AI agents -- the one from NetworkChuck's
# video -- on paperclip.marcpartensky.com.
#
# No nixpkgs package (Node + React): the official OCI image is published on
# ghcr.io for linux/amd64 and linux/arm64, so tower only PULLS it. Nothing is
# built here and the app is not part of the system closure.
#
# Chain: Pangolin (paperclip.marcpartensky.com, SSO Zitadel) -> newt (site
# tower) -> 127.0.0.1:9080 (Sablier front, services/sablier) -> 127.0.0.1:3102
# (nginx theme front below) -> 127.0.0.1:3100 (this container). From the
# tailnet: https://paperclip (intra proxy, same theme front, same door).
# Loopback callers that must keep their own process identity (the hermes-tools
# MCP module, the agents' API callbacks) keep talking to 3100 directly: the
# local_trusted board classification reads the peer process ancestry, and a
# proxy in between would mask an agent run behind the proxy's own ancestry.
#
# Choices worth knowing:
#
# - Postgres is EXTERNAL (role/database "paperclip" on tower's own server,
#   like every other service here) instead of the embedded one the image ships
#   with: the backup story and the observability are then the same as the rest
#   of the host. DATABASE_URL is what selects the mode, and an empty database
#   gets its migrations on first boot.
#
# - The app has NO self-hosted OIDC client (SSO is a Cloud feature), and its
#   own Better Auth login would be a SECOND password in front of the Pangolin
#   SSO the whole house already uses. So the instance runs in `local_trusted`
#   mode: every request from the proxy is an implicit board actor, the board
#   opens without any login, and Pangolin SSO (auth.sso-enabled below) remains
#   the single gate on the public domain. `local_trusted` is only legal with
#   exposure=private, which is what we have. Consequence, stated plainly: the
#   tailnet names (https://paperclip, paperclip.intra...) bypass Pangolin, so
#   anything on the tailnet is board -- same trust model as the rest of the
#   tailnet-only services.
#
# - Sablier gates the URL with a DOOR, it does not stop the app: Paperclip
#   schedules agent runs, routines and heartbeats on its own clock, and stopping
#   the container to save RAM would abort the work in flight. Same trade-off,
#   honestly stated, as hermes-webapp: the waiting page saves no RAM here, it
#   keeps a public URL closed unless it was asked for recently. The door is
#   therefore a 2 MB `sleep infinity` pod carrying the sablierapp.dev labels
#   (paperclip-door), scaled 0/1 by the kubernetes provider; the app's own
#   Deployment is never touched.
#
# - MCP: Paperclip exposes its own MCP server at POST /mcp/paperclip (stateless
#   Streamable HTTP) as soon as PAPERCLIP_PUBLIC_URL is set on an authenticated
#   instance. Nothing to deploy: it is part of the app.
#
# - That implicit board is not free: the app only grants it to a caller whose
#   peer socket it can resolve to a local operator process, so the container
#   runs with hostPID, CAP_SYS_PTRACE and uid 0, and the image's entrypoint
#   (usermod + gosu down to `node`) is bypassed. Cost, plainly: this pod can
#   read the /proc of host processes. Alternative was a second password, which
#   is exactly what this instance exists to avoid.
#
# - Agents: `opencode_local` adapter, model served by the laptop's llama-swap
#   (only GPU in the house) through OPENCODE_CONFIG=/etc/paperclip/opencode.json.
#   No model credential of marc's is copied into the container; the "tower
#   ollama" AI connection on the company is the fallback for the native runner.
#   Measured limit, 09/12/2026: on that 6 GB GPU only ornith-9b (16k ctx) is
#   fast, and long runs die on a ContextOverflowError; the 65k/262k models
#   (arete, qwen3.8-27b, gemma4-26b-a4b, lfm2.5) run at ~3 tok/s. Short tasks
#   work as is; long-horizon agents need a cloud key pasted in the Paperclip UI
#   (its own connection form accepts HTTPS, which is all a hosted provider needs).
{ config, lib, pkgs, ... }:
let
  cfg = config.services.paperclip;

  domain = "paperclip.marcpartensky.com";
  port = 3100;
  # nginx theme front (below): browsers land here, the app stays on `port`.
  themePort = 3102;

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
        DATABASE_URL=postgresql://paperclip:${config.sops.placeholder.paperclip_db_password}@127.0.0.1:5432/paperclip?sslmode=require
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
        hostssl paperclip  paperclip  127.0.0.1/32  scram-sha-256
      '';
    };

    # ensureUsers does not set a password: align the role with the sops secret.
    # The unit refuses to run on an unreadable/empty secret, otherwise psql gets
    # an empty password and CLEARS the role's password (see reactive-resume).
    systemd.services.paperclip-db-password = {
      description = "Aligns the postgres role password of paperclip with the sops secret";
      wantedBy = [ "multi-user.target" ];
      before = [ "k3s-app-paperclip.service" ];
      requiredBy = [ "k3s-app-paperclip.service" ];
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
    # Owner root: the server itself runs as root (see the pod below), so a
    # node-owned data dir makes it refuse to start ("secrets must be owned by
    # the Paperclip process user", measured 09/12/2026).
    #
    # Model provider for the agents: OpenCode reads this file (OPENCODE_CONFIG)
    # and talks to the laptop's llama-swap, the only box with a usable GPU.
    # `swap` is a free provider name; OpenCode only needs an OpenAI-compatible
    # base URL, so no credential of marc's is copied into the container.
    # It lives on the mounted volume, not in /etc: the pod keeps the image's
    # own /etc, so an environment.etc file would never be visible inside.
    systemd.tmpfiles.rules = [
      "d ${dataDir} 0750 0 0 -"
      "d ${dataDir}/workspace 0755 0 0 -"
      "d ${dataDir}/.config/opencode 0755 0 0 -"
      "f+ ${dataDir}/.config/opencode/opencode.json 0644 0 0 - ${builtins.toJSON {
        "$schema" = "https://opencode.ai/config.json";
        provider.swap = {
          npm = "@ai-sdk/openai-compatible";
          name = "laptop llama-swap";
          options = {
            baseURL = "http://laptop:8080/v1";
            apiKey = "local";
          };
          models = {
            # limit.context is what OpenCode budgets against: without it the CLI
            # assumes the model's advertised window and the loop dies on a
            # ContextOverflowError (measured with a 8k-context model).
            "gemma4-26b-a4b" = {
              name = "Gemma4 26B A4B";
              limit = {
                context = 262144;
                output = 16384;
              };
            };
            "lfm2.5-8b-a1b" = {
              name = "LFM2.5 8B A1B";
              limit = {
                context = 65536;
                output = 8192;
              };
            };
            "arete-27b" = {
              name = "Arete 27B";
              limit = {
                context = 65536;
                output = 8192;
              };
            };
            "qwen3.8-27b-iq1s" = {
              name = "Qwen3.8 27B IQ1S";
              limit = {
                context = 65536;
                output = 8192;
              };
            };
          };
        };
      }}"
    ];

    # k3s pod (services/k3s-apps), hostNetwork: the app binds 127.0.0.1:3100
    # itself, exactly like the `--network=host` podman container it replaces,
    # so the intra proxy and the Sablier front keep the same target.
    services.k3sApps.paperclip = {
      inherit image;
      envFiles = [config.sops.templates."paperclip.env".path];
      # local_trusted grants the implicit board only to a caller it can identify
      # as a local operator process (it looks the peer socket up in /proc). In a
      # private PID namespace every caller -- Traefik, curl on the host -- is
      # invisible and is classified as an agent run, so every request 403s with
      # "Board access required" (measured 09/12/2026). Host PID namespace is
      # what makes that classification work; agents it spawns are still denied
      # because the runner marks their process environment.
      hostPID = true;
      # The same lookup readlinks /proc/<peer>/fd, which is gated by
      # ptrace_may_access: the app runs as uid 1000 and the callers are root
      # (Traefik) or another uid (host tools), so without CAP_SYS_PTRACE every
      # readlink is EACCES and every caller is classified as an agent run
      # (measured 09/12/2026). Cost, stated plainly: this pod can read the fds
      # of host processes. It is a single-tenant host app on the loopback and
      # the alternative is a second password in front of the Pangolin SSO.
      containerSecurityContext.capabilities.add = ["SYS_PTRACE"];
      # And the process holding those capabilities has to be root: the image's
      # `node` user (200999) gets effective=0 for everything k8s adds, and the
      # callers are root (sablier front) or the `traefik` user, so a non-root
      # server still cannot read a single fd. Data dir stays writable: root
      # bypasses its 750 node:node mode.
      containerSecurityContext.runAsUser = 0;
      containerSecurityContext.runAsGroup = 0;
      # Bypass docker-entrypoint.sh: it remaps the `node` account with usermod,
      # which refuses while any process runs under that uid (with hostPID that
      # includes every other container's leftovers), and it gosu's down to a
      # non-root uid, dropping the capabilities the boundary needs. Running the
      # server straight as root is the only shape that classifies callers.
      entrypoint = [
        "/usr/bin/tini"
        "-s"
        "--"
        "node"
        "server/dist-runtime/index.mjs"
      ];
      env = {
        # loopback bind: the pod is on hostNetwork, so the app is
        # reachable by newt/Traefik and by nothing else (no LAN, no tailnet).
        HOST = "127.0.0.1";
        PORT = toString port;
        PAPERCLIP_HOME = "/paperclip";
        # Agents run the OpenCode CLI (adapter opencode_local): point it at the
        # provider file above instead of a per-container $HOME/.config.
        OPENCODE_CONFIG = "/paperclip/.config/opencode/opencode.json";
        # No login of our own: the board is implicit, Pangolin SSO is the gate
        # (see the header). Exposure must stay private for this mode.
        PAPERCLIP_DEPLOYMENT_MODE = "local_trusted";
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
        # postgres only accepts TLS on loopback now, and its certificate is
        # self-signed: node verifies the chain, so the cert is handed over as a
        # trusted CA (mounted read-only below) instead of turning verification
        # off. sslmode=require in DATABASE_URL stays an encryption floor.
        NODE_EXTRA_CA_CERTS = "/etc/postgresql-tls/server.crt";
      } // cfg.environment;
      volumes = [
        "${dataDir}:/paperclip"
        "/var/lib/postgresql/tls:/etc/postgresql-tls:ro"
      ];
      # Guard rail: the agent runners are children of this container, a runaway
      # one must not take the whole host down.
      limits.memory = "8Gi";
      after = ["postgresql.service" "paperclip-db-password.service"];
      # First start pulls the image (2-3 GiB) and runs the migrations of an
      # empty database: the pod retries on its own, a readiness probe is
      # enough. The app's own /api/health is what the door and the operator read.
      readinessCmd = ["/bin/sh" "-c" "curl -fsS http://127.0.0.1:${toString port}/api/health"];
    };

    # The door, not the app: see the header. Paperclip keeps RUNNING when the
    # URL closes, so the Sablier group is carried by a 2 MB sleeper, not by the
    # app's Deployment: the kubernetes provider scales the labelled workload,
    # and scaling paperclip itself would abort the agent runs in flight.
    services.k3sApps.paperclip-door = {
      image = "docker.io/library/alpine:3.22";
      entrypoint = ["/bin/sleep"];
      cmd = ["infinity"];
      hostNetwork = false;
      limits.memory = "16Mi";
      labels = {
        "sablierapp.dev/enable" = "true";
        "sablierapp.dev/group" = "paperclip";
      };
    };

    # ---- theme front (Hermes desktop palette) -----------------------------
    # Same pattern as the AdGuard theme front (modules/nixos/nginx/
    # adguard-theme): no file of the image is modified, an upstream rebuild
    # cannot break the theme as long as the HTML keeps a </head> and the
    # shadcn-style tokens keep their names. The injected stylesheet only
    # redefines the tokens on .dark (and the accent roles in light mode);
    # every var() the app derives from them (color-mix tiles, hovers) follows.
    # Both browser doors point HERE (Sablier target below, intra-hosts.nix);
    # 3100 stays direct for loopback API callers, see the header.
    services.nginx.commonHttpConfig = lib.mkDefault ''
      map $http_upgrade $connection_upgrade {
        default upgrade;
        "" close;
      }
    '';

    services.nginx.virtualHosts."paperclip-theme" = {
      # TLS terminated upstream: nginx only serves local HTTP.
      listen = [
        {
          addr = "127.0.0.1";
          port = themePort;
          ssl = false;
        }
      ];
      locations = {
        "/" = {
          proxyPass = "http://127.0.0.1:${toString port}";
          extraConfig = ''
            # sub_filter works on text: refuse upstream compression,
            # otherwise nothing is replaced and the theme is silently absent.
            proxy_set_header Accept-Encoding "";
            # Live-events websocket + unbuffered streaming responses.
            proxy_http_version 1.1;
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $connection_upgrade;
            proxy_buffering off;
            sub_filter_types text/html;
            sub_filter_once on;
            sub_filter '</head>' '<link rel="stylesheet" href="/__hermes-desktop.css"></head>';
          '';
        };

        # Served by nginx, not by the app: no file of the image is touched.
        "= /__hermes-desktop.css" = {
          alias = ./hermes-desktop.css;
          extraConfig = ''
            default_type text/css;
            add_header Cache-Control "max-age=600";
          '';
        };
      };
    };

    # ---- sablier door -------------------------------------------------------
    services.sablier.enable = lib.mkDefault true;

    # kubernetes provider (services/sablier): the group is the door Deployment
    # declared above, and the front forwards to the theme front (3102) once
    # the door reports ready. Same waiting page, same Pangolin target (the
    # intra proxy on 9080) as the podman door it replaces.
    services.sablier.kubernetesFrontedServices.paperclip = {
      displayName = "Paperclip";
      publicHost = domain;
      intraName = "paperclip";
      target = "http://127.0.0.1:${toString themePort}";
      sessionDuration = "15m";
    };

    # ---- Pangolin -----------------------------------------------------------
    # Target = the Sablier front, not the container: it serves the waiting page,
    # opens the door, then proxies to the theme front (127.0.0.1:3102, which
    # forwards to the app on 3100). Healthcheck on /ping, which
    # Traefik answers before any router, so the probe does NOT wake the door.
    services.newt.blueprint.proxy-resources.paperclip = {
      name = "paperclip";
      protocol = "http";
      full-domain = domain;
      auth.sso-enabled = true;
      auth.auto-login-idp = 1; # idp 1 = Zitadel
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
