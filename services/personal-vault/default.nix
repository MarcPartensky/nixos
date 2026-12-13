{
  config,
  lib,
  options,
  pkgs,
  ...
}:
let
  cfg = config.services.personal-vault;
  inherit (lib)
    mkIf
    mkMerge
    mkOption
    mkEnableOption
    types
    ;

  yaml = pkgs.formats.yaml { };

  # Assigning into services.k3s / services.newt only compiles when those modules
  # are imported: mkIf-false definitions are pruned before the merge, so the
  # guards keep this module usable on a host that has neither.
  hasK3s = options.services ? k3s;
  hasNewt = options.services ? newt && options.services.newt ? blueprint;
  hasSablier = options.services ? sablier && options.services.sablier ? systemdFrontedServices;

  # Sablier door of the dev loop. The workload is NOT on this host: the units
  # live in the `hermes` user session on the laptop, so the door is an ssh hop.
  # Sablier only maps the unit state (active -> ready), which is why the start
  # script has to wait for the app: cargo watch may be recompiling.
  doorStart = pkgs.writeShellScript "aivault-sablier-start" ''
    set -eu
    ssh -o BatchMode=yes -o ConnectTimeout=10 ${lib.escapeShellArg cfg.devWatch.sshTarget} \
      'systemctl --user reset-failed ${lib.concatStringsSep " " cfg.devWatch.units} >/dev/null 2>&1 || true; systemctl --user start ${lib.concatStringsSep " " cfg.devWatch.units}'
    for _ in $(${pkgs.coreutils}/bin/seq 1 240); do
      if ${pkgs.curl}/bin/curl -sf -o /dev/null --max-time 3 http://100.64.0.4:9167/healthz; then
        exit 0
      fi
      ${pkgs.coreutils}/bin/sleep 1
    done
    echo "aivault dev: /healthz on 100.64.0.4:9167 did not answer within 240s" >&2
    exit 1
  '';

  doorStop = pkgs.writeShellScript "aivault-sablier-stop" ''
    set -eu
    ssh -o BatchMode=yes -o ConnectTimeout=10 ${lib.escapeShellArg cfg.devWatch.sshTarget} \
      'systemctl --user stop ${lib.concatStringsSep " " cfg.devWatch.units}'
  '';

  env = name: value: { inherit name value; };

  # Where Pangolin actually points. With the dev loop the target is the Sablier
  # front (Traefik, /ping answers before any router), not the pod: that is what
  # makes the domain sleep.
  devLoop = cfg.devWatch.enable && hasSablier;
  pangolinPort = if devLoop then config.services.sablier.front.port else cfg.port;
  pangolinPath = if devLoop then "/ping" else "/healthz";

  pod = [
    {
      apiVersion = "v1";
      kind = "Namespace";
      metadata.name = cfg.namespace;
    }
    {
      apiVersion = "apps/v1";
      kind = "Deployment";
      metadata = {
        name = "personal-vault";
        namespace = cfg.namespace;
        labels.app = "personal-vault";
      };
      spec = {
        replicas = 1;
        # hostNetwork means two pods cannot hold the same loopback port, so a
        # RollingUpdate would deadlock in CrashLoop.
        strategy.type = "Recreate";
        selector.matchLabels.app = "personal-vault";
        template = {
          metadata.labels.app = "personal-vault";
          spec = {
            hostNetwork = true;
            dnsPolicy = "ClusterFirstWithHostNet";
            securityContext = {
              runAsUser = cfg.uid;
              runAsGroup = cfg.gid;
              runAsNonRoot = true;
            };
            containers = [
              {
                name = "personal-vault";
                image = cfg.imageName;
                imagePullPolicy = "Never";
                ports = [
                  {
                    name = "http";
                    containerPort = cfg.port;
                    hostPort = cfg.port;
                  }
                ];
                env = [
                  # Loopback only: with hostNetwork this is the host loopback, so
                  # Pangolin's target works and the port is not reachable from the
                  # tailnet. Do not lean on the firewall to close it.
                  (env "PVAULT_LISTEN" "127.0.0.1:${toString cfg.port}")
                  (env "PVAULT_PUBLIC_URL" cfg.publicUrl)
                  # Local Postgres, trust authentication on loopback: no password
                  # to keep in a secret.
                  (env "PVAULT_DATABASE_URL" "postgres://${cfg.database.user}@127.0.0.1:5432/${cfg.database.name}")
                  (env "RUST_LOG" "pvault_server=info,tower_http=warn")
                ]
                ++ map (k: {
                  name = k;
                  valueFrom.secretKeyRef = {
                    name = cfg.secret.name;
                    key = k;
                  };
                }) cfg.secret.keys;
                readinessProbe = {
                  httpGet = {
                    path = "/healthz";
                    port = cfg.port;
                    # Required: with hostNetwork the kubelet probes the pod IP
                    # unless told otherwise, and a loopback-bound server refuses.
                    host = "127.0.0.1";
                  };
                  initialDelaySeconds = 3;
                  periodSeconds = 15;
                };
                livenessProbe = {
                  httpGet = {
                    path = "/healthz";
                    port = cfg.port;
                    host = "127.0.0.1";
                  };
                  initialDelaySeconds = 10;
                  periodSeconds = 60;
                };
                securityContext = {
                  allowPrivilegeEscalation = false;
                  capabilities.drop = [ "ALL" ];
                };
                resources = {
                  requests = {
                    cpu = "50m";
                    memory = "96Mi";
                  };
                  limits.memory = "256Mi";
                };
              }
            ];
          };
        };
      };
    }
  ];
in
{
  options.services.personal-vault = {
    enable = mkEnableOption "personal-vault — zero-knowledge context store for agents";



    imageName = mkOption {
      type = types.str;
      default = "personal-vault:0.1.0";
      description = "Image tag inside the cluster; must match the built tarball.";
    };

    imageFile = mkOption {
      type = types.str;
      default = "/var/lib/hermes/personal-vault/personal-vault-oci.tar";
      description = "OCI tarball imported into containerd at activation (built off tower).";
    };

    port = mkOption {
      type = types.port;
      default = 9165;
      description = "Loopback port the pod binds (hostNetwork); the target Pangolin points at.";
    };

    namespace = mkOption {
      type = types.str;
      default = "personal-vault";
    };

    uid = mkOption {
      type = types.int;
      default = 986;
    };

    gid = mkOption {
      type = types.int;
      default = 986;
    };

    domain = mkOption {
      type = types.str;
      default = "aivault.marcpartensky.com";
    };

    publicUrl = mkOption {
      type = types.str;
      default = "https://${cfg.domain}";
      description = "Origin the browser sees; drives the OIDC redirect_uri.";
    };

    secret = {
      name = mkOption {
        type = types.str;
        default = "personal-vault-env";
        description = "Kubernetes Secret the pod reads (one key per environment variable).";
      };
      envFile = mkOption {
        type = types.str;
        default = "/run/secrets/personal-vault.env";
        description = ''
          Env file applied into the Secret at activation. Holds the OIDC client
          secret, the session secret and the bootstrap token; never in the store.
        '';
      };
      keys = mkOption {
        type = types.listOf types.str;
        default = [
          "PVAULT_SESSION_SECRET"
          "PVAULT_OIDC_ISSUER"
          "PVAULT_OIDC_CLIENT_ID"
          "PVAULT_OIDC_CLIENT_SECRET"
          "PVAULT_OIDC_SCOPE"
          "PVAULT_BOOTSTRAP_TOKEN"
        ];
        description = "Keys pulled from the Secret into the pod.";
      };
      # No builtins.pathExists here: outside the store it is always false in pure
      # eval, so the unit would silently never exist.
      manage = mkOption {
        type = types.bool;
        default = true;
        description = "Apply the Secret at activation from secret.envFile.";
      };
    };

    database = {
      name = mkOption {
        type = types.str;
        default = "personal_vault";
      };
      user = mkOption {
        type = types.str;
        default = "personal_vault";
      };
    };

    settings = mkOption {
      type = yaml.type;
      default = { };
      description = "Server configuration file content (never secrets).";
    };

    k3s.enable = mkOption {
      type = types.bool;
      default = true;
    };

    pangolin.enable = mkOption {
      type = types.bool;
      default = true;
    };

    devWatch = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Serve the working tree instead of the pod: aivault.marcpartensky.com
          points at the cargo-watch instance on the laptop (intra-hosts name
          `aivault`), and a Sablier door starts/stops it. Set to false to put
          the domain back on the k3s pod (port 9165).
        '';
      };

      sshTarget = mkOption {
        type = types.str;
        default = "laptop";
        description = ''
          SSH host that runs the dev units, as seen by the `hermes` user
          (whose key is the only one wired to the laptop).
        '';
      };

      units = mkOption {
        type = types.listOf types.str;
        default = [
          "pvault-web-watch.service"
          "pvault-cargo.service"
        ];
        description = "User units (on the laptop) started and stopped by the door.";
      };
    };
  };

  config = mkMerge [
    (mkIf cfg.enable {
      services.postgresql = {
        enable = lib.mkDefault true;
        ensureDatabases = [ cfg.database.name ];
        ensureUsers = [
          {
            name = cfg.database.user;
            ensureDBOwnership = true;
          }
        ];
      };

      environment.etc."personal-vault/config.yml".source =
        yaml.generate "personal-vault.yml" cfg.settings;
      environment.etc."personal-vault/schema.sql".source = ./sql/schema.sql;

      # Idempotent schema. Ordered after postgresql-setup.service: that is the
      # unit which creates ensureDatabases/ensureUsers.
      systemd.services.personal-vault-schema = {
        description = "personal-vault database schema";
        after = [
          "postgresql.service"
          "postgresql-setup.service"
        ];
        requires = [ "postgresql.service" ];
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = "postgres";
          ExecStart = "${config.services.postgresql.package}/bin/psql -v ON_ERROR_STOP=1 -d ${cfg.database.name} -f /etc/personal-vault/schema.sql";
          # The file is loaded by postgres, so every object belongs to it and the
          # service role would log "permission denied for table account" on its
          # first query. The schema is therefore granted to the service role.
          #
          # `alter schema public owner to <role>` and `reassign owned by postgres`
          # are NOT options: since Postgres 15 the public schema carries system
          # objects owned by postgres, and both statements abort the unit with
          # "cannot reassign ownership of objects owned by role postgres because
          # they are required by the database system" (measured: every switch
          # ended with status 4). Grants are enough and stay idempotent.
          ExecStartPost = "${config.services.postgresql.package}/bin/psql -v ON_ERROR_STOP=1 -d ${cfg.database.name} -c \"grant all on schema public to ${cfg.database.user}; grant all on all tables in schema public to ${cfg.database.user}; grant all on all sequences in schema public to ${cfg.database.user}; grant all on all functions in schema public to ${cfg.database.user};\"";
        };
      };
    })

    (mkIf (cfg.enable && cfg.k3s.enable && hasK3s) {
      systemd.services.personal-vault-image = {
        description = "personal-vault: import the OCI image into containerd";
        wantedBy = [ "multi-user.target" ];
        after = [ "k3s.service" ];
        requires = [ "k3s.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          if [ -f ${cfg.imageFile} ]; then
            ${config.services.k3s.package}/bin/k3s ctr images import ${cfg.imageFile}
          else
            echo "personal-vault: ${cfg.imageFile} absent, build it elsewhere: nix build .#image" >&2
          fi
        '';
      };

      systemd.services.personal-vault-secret = mkIf cfg.secret.manage {
        description = "personal-vault: apply the Secret from ${cfg.secret.envFile}";
        wantedBy = [ "multi-user.target" ];
        after = [ "k3s.service" ];
        requires = [ "k3s.service" ];
        before = [ "personal-vault-image.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -eu
          KUBECTL="${config.services.k3s.package}/bin/k3s kubectl"
          # The Namespace is part of the pod manifest list, applied by k3s on
          # its own schedule: creating the Secret must not depend on that race
          # ("namespaces \"personal-vault\" not found" at activation). Apply it
          # here too, idempotently.
          $KUBECTL create namespace ${cfg.namespace} --dry-run=client -o yaml | $KUBECTL apply -f -
          $KUBECTL -n ${cfg.namespace} create secret generic ${cfg.secret.name} \
            --from-env-file=${cfg.secret.envFile} \
            --dry-run=client -o yaml | $KUBECTL apply -f -
        '';
      };

      services.k3s.manifests.personal-vault = {
        target = "personal-vault.yaml";
        content = pod;
      };
    })

    (mkIf (cfg.enable && cfg.devWatch.enable && hasSablier) {
      # Door of the dev loop. The workload lives on the laptop, so no systemd
      # unit of this host holds it: these units are an ssh hop, and Sablier only
      # reads their state (active -> ready, inactive -> stopped).
      systemd.units."aivault-dev-sablier.service" = {
        # Raw text because Sablier reads the [X-Sablier] section of the unit
        # FILE; nixpkgs' unitConfig writes every key into [Unit].
        text = ''
          [Unit]
          Description=Sablier door: start the aivault dev loop (laptop) on first request, stop it when idle

          [X-Sablier]
          Enable=true
          Group=aivault

          [Service]
          # The only ssh key wired to the laptop is hermes', so the door runs as
          # hermes instead of root.
          User=hermes
          Type=oneshot
          RemainAfterExit=yes
          TimeoutStartSec=300
          TimeoutStopSec=60
          ExecStart=${doorStart}
          ExecStop=${doorStop}
        '';
        enable = true;
      };

      # `aivault` is the modules/intra-hosts.nix name (-> 100.64.0.4:9167, the
      # laptop). publicHost adds the loopback router newt targets on the front.
      services.sablier.systemdFrontedServices.aivault = {
        group = "aivault";
        unit = "aivault-dev-sablier.service";
        displayName = "AI Vault (dev, cargo watch)";
        publicHost = cfg.domain;
        # A tab left open counts as traffic and keeps the door open: 15 min of
        # silence means the laptop can stop the compiler and the server.
        sessionDuration = "15m";
      };
    })

    (mkIf (cfg.enable && cfg.pangolin.enable && hasNewt) {
      # Same shape as every other blueprint entry: newt only understands a
      # `targets` list, a singular `target` string is silently skipped and the
      # domain then answers Pangolin's own 404.
      #
      # With the dev loop the target is the Sablier front on 9080: Traefik owns
      # the Host router (custom host router for cfg.domain -> service aivault),
      # and /ping is answered by Traefik itself, so the healthcheck never wakes
      # the laptop.
      services.newt.blueprint.proxy-resources.personal-vault = {
        name = "personal-vault";
        protocol = "http";
        full-domain = cfg.domain;
        # The app runs its own OIDC flow against Zitadel; Pangolin's SSO in front
        # of it would stack a second login.
        auth.sso-enabled = false;
        targets = [
          {
            hostname = "127.0.0.1";
            port = pangolinPort;
            method = "http";
            healthcheck = {
              enabled = true;
              hostname = "127.0.0.1";
              port = pangolinPort;
              path = pangolinPath;
              scheme = "http";
              mode = "http";
              method = "GET";
            };
          }
        ];
      };
    })
  ];
}
