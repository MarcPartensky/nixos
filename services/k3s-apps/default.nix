# services/k3s-apps: the single way to run an OCI container on tower.
#
# WHY THIS MODULE
# tower ran two container runtimes at once: podman (rootful, through
# virtualisation.oci-containers and /etc/containers/systemd quadlets) and k3s.
# The audit of 09/12/2026 measured 4.4 GiB of rootful podman containers against
# 0.73 GiB of k3s pods: two control planes, two ways to declare a service, two
# places to look when one is down, and a root daemon owning the containers.
# This module keeps ONE runtime: k3s. It is the missing piece between
# services.k3s.manifests (raw manifests, no env-file plumbing) and the app
# modules (which know image, ports, volumes and sops env files).
#
# Shape of a deployment:
#   - a Namespace (the app's name by default);
#   - a Deployment, one replica, Recreate strategy (never two pods at once);
#   - the secret: envFiles are sops-rendered files, turned into a Secret
#     <name>-env by a oneshot (`k3s kubectl create secret ... | apply`), and
#     injected with envFrom. No secret value ever enters the nix store.
#   - the manifest goes into services.k3s.manifests, i.e. k3s' own addon
#     controller applies it from /var/lib/rancher/k3s/server/manifests. Same
#     pattern as services/personal-vault, services/jellyfin, services/termix.
#
# NETWORKING: two shapes, both faithful to what podman did.
#   - hostNetwork = true: the container binds the host port itself (the podman
#     `--network=host` case). Used by the pods that must reach Postgres,
#     Navidrome or the k3s API on 127.0.0.1.
#   - hostNetwork = false + ports with hostPort/hostIP: k3s' portmap CNI plugin
#     publishes <hostIP>:<hostPort> -> <containerPort>, which is podman's
#     `-p 127.0.0.1:8556:8502` (the image binds 8502, the host exposes 8556).
#     This is the only way to remap a port, and the only way to run two
#     containers in one pod over loopback without touching the host network.
#
# ROOTFUL vs ROOTLESS (the honest part)
# The k3s SERVER stays rootful. Real rootless k3s (--rootless) is experimental
# and detaches the network: it creates its own netns, and the k3s docs state
# "the only way to access Services run in K3s from the host is to set up port
# forwards to the K3s network namespace" (LoadBalancer services only, with a
# +10000 offset). hostNetwork would then point at the RootlessKit netns, not at
# the host loopback, and every 127.0.0.1:<port> target of Pangolin/newt would
# stop answering. What this module removes is the ROOTFUL PODMAN layer, and it
# runs each container as a non-root uid where the image allows it
# (podSecurityContext runAsUser/runAsGroup, readOnlyRootFilesystem, cap drops).
#
# MIGRATION RULE (one service at a time, never half-way): the old podman unit
# must release the host port BEFORE the pod binds it, otherwise both crashloop.
#   systemctl disable --now podman-<name>
#   podman rm -f <name>
# then `just nixos`. See services/quadlets/containers.nix for the same rule on
# the quadlet side.
#
# FOOTGUN: removing an app from this module removes the manifest, but k3s does
# not garbage-collect what a removed manifest created. Delete it by hand:
#   kubectl -n <ns> delete deploy <name>
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.services.k3sApps;

  # "host:container[:ro]" -> hostPath volume + mount. Same syntax as the podman
  # volumes the modules used, so a conversion is a copy-paste.
  parseMount = spec: let
    parts = lib.splitString ":" spec;
    last = builtins.elemAt parts (builtins.length parts - 1);
  in {
    host = builtins.elemAt parts 0;
    mount = builtins.elemAt parts 1;
    readOnly = builtins.length parts > 2 && last == "ro";
  };

  mkPort = p:
    {
      inherit (p) containerPort;
      protocol = p.protocol or "TCP";
    }
    // lib.optionalAttrs ((p.hostPort or null) != null) {inherit (p) hostPort;}
    // lib.optionalAttrs ((p.hostIP or null) != null) {inherit (p) hostIP;};

  # One container spec. `extra` are raw k8s fields merged on top (used by the
  # sidecar containers of a pod, and for exotic securityContext blocks).
  # `volName` resolves a host path to the pod-wide volume name: a sidecar must
  # reference the volumes declared for the whole pod, not its own index.
  mkContainer = volName: name: c: let
    mounts = map parseMount c.volumes;
  in
    {
      inherit name;
      inherit (c) image;
      imagePullPolicy =
        if c.pull == "newer"
        then "Always"
        else "IfNotPresent";
      # oci-containers `cmd` = arguments to the image entrypoint, which is
      # k8s `args`. `command` (an entrypoint override) stays explicit.
      command = c.entrypoint;
      args = c.cmd;
      env = lib.mapAttrsToList (k: v: {
        name = k;
        # k3sApps manifests are rendered by pkgs.formats.yaml_1_2 (remarshal),
        # which quotes "true"/"false" but emits YAML 1.1/1.2 bool words such as
        # off/on/yes/no bare. Kubernetes then parses the env value as a bool
        # and rejects the whole manifest (EnvVar.value must be a string):
        # octo sat at 0 replicas for 10 days over Metadata__AnimatedArt="off".
        # Quote the unsafe words explicitly so the manifest always carries a
        # string, whatever the app declares.
        value =
          let
            s = toString v;
            yamlWord = lib.toLower s;
          in
            if builtins.elem yamlWord ["off" "on" "yes" "no" "y" "n" "~" "null"]
            then "\"${s}\""
            else s;
      }) c.env;
      ports = map mkPort c.ports;
      volumeMounts =
        map (m:
          {
            name = volName m.host;
            mountPath = m.mount;
          }
          // lib.optionalAttrs m.readOnly {readOnly = true;})
        mounts;
      resources.limits = c.limits;
    }
    // lib.optionalAttrs (c.envFiles != []) {
      envFrom = [{secretRef.name = "${name}-env";}];
    }
    // lib.optionalAttrs (c.readinessCmd != []) {
      readinessProbe = {
        exec.command = c.readinessCmd;
        initialDelaySeconds = 5;
        periodSeconds = 30;
        timeoutSeconds = 5;
        failureThreshold = 3;
      };
    }
    // lib.optionalAttrs (c.readinessHttpGet != null) {
      readinessProbe = {
        httpGet = c.readinessHttpGet;
        initialDelaySeconds = 5;
        periodSeconds = 10;
        timeoutSeconds = 3;
        # Generous: a cold .NET boot plus a schema migration is tens of
        # seconds, and Sablier holds the visitor on its waiting page until
        # the pod reports ready.
        failureThreshold = 30;
      };
    }
    // lib.optionalAttrs (c.containerSecurityContext != {}) {
      securityContext = c.containerSecurityContext;
    };

  # A sidecar is declared as raw attrs: give it the same defaults as an app.
  containerDefaults = {
    pull = "missing";
    cmd = [];
    entrypoint = [];
    args = [];
    env = {};
    ports = [];
    volumes = [];
    tmpfs = [];
    limits = {};
    readinessCmd = [];
    readinessHttpGet = null;
    containerSecurityContext = {};
    envFiles = [];
  };

  mkManifest = name: app: let
    sidecarsRaw = map (c: containerDefaults // c) app.extraContainers;
    # Every host path of the pod, main container first, deduplicated: a sidecar
    # that mounts the same directory reuses the same volume.
    hosts = lib.unique (map (spec: (parseMount spec).host)
      (app.volumes ++ lib.concatMap (c: c.volumes) sidecarsRaw));
    volName = host:
      builtins.getAttr host
      (builtins.listToAttrs (lib.imap0 (i: h: lib.nameValuePair h "v${toString i}") hosts));
    tmpfsVolumes =
      lib.imap0 (i: _: {
        name = "t${toString i}";
        emptyDir.medium = "Memory";
      })
      app.tmpfs;
    tmpfsMounts =
      lib.imap0 (i: path: {
        name = "t${toString i}";
        mountPath = path;
      })
      app.tmpfs;
    main =
      mkContainer volName name app
      // {
        volumeMounts = (mkContainer volName name app).volumeMounts ++ tmpfsMounts;
      };
    sidecars = map (c: mkContainer volName c.name c) sidecarsRaw;
    volumes =
      map (host: {
        name = volName host;
        hostPath.path = host;
      })
      hosts
      ++ tmpfsVolumes;
  in [
    {
      apiVersion = "v1";
      kind = "Namespace";
      metadata.name = app.namespace;
    }
    {
      apiVersion = "apps/v1";
      kind = "Deployment";
      metadata = {
        inherit name;
        namespace = app.namespace;
        labels = {app = name;} // app.labels;
      };
      spec = {
        inherit (app) replicas;
        # Recreate, never RollingUpdate: one host port, one pod.
        strategy.type = "Recreate";
        selector.matchLabels.app = name;
        template = {
          metadata = {
            labels.app = name;
            annotations = app.annotations;
          };
          spec =
            {
              hostNetwork = app.hostNetwork;
              hostPID = app.hostPID;
              # Without this, a host-networked pod resolves nothing through
              # the cluster DNS.
              dnsPolicy =
                if app.hostNetwork
                then "ClusterFirstWithHostNet"
                else "ClusterFirst";
              terminationGracePeriodSeconds = app.terminationGracePeriodSeconds;
              volumes = volumes;
              containers = [main] ++ sidecars;
            }
            // lib.optionalAttrs (app.podSecurityContext != {}) {
              securityContext = app.podSecurityContext;
            };
        };
      };
    }
  ];

  # Namespace + Secret, before k3s' addon controller gets to the manifest. A pod
  # that starts first waits in CreateContainerConfigError and then starts by
  # itself: the race is self-healing, the ordering is only here to keep the logs
  # clean.
  mkSecretUnit = name: app: {
    description = "k3s app ${name}: namespace + env secret from sops";
    wantedBy = ["multi-user.target"];
    after =
      [
        "k3s.service"
        "sops-install-secrets.service"
      ]
      ++ app.after;
    wants = ["network-online.target"];
    requires = ["k3s.service"];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = let
      kubectl = "${config.services.k3s.package}/bin/k3s kubectl";
    in ''
      set -eu
      # k3s answers on the supervisor before the apiserver accepts writes.
      for _ in $(seq 1 60); do
        ${kubectl} get --raw /readyz >/dev/null 2>&1 && break
        sleep 2
      done
      ${kubectl} create namespace ${app.namespace} --dry-run=client -o yaml | ${kubectl} apply -f -
      ${lib.concatMapStringsSep "\n" (f: ''
          if [ ! -r "${toString f}" ]; then
            echo "k3s-app ${name}: unreadable env file ${toString f}" >&2
            exit 1
          fi
        '')
        app.envFiles}
      ${kubectl} -n ${app.namespace} create secret generic ${name}-env \
        ${lib.concatMapStringsSep " " (f: "--from-env-file=${toString f}") app.envFiles} \
        --dry-run=client -o yaml | ${kubectl} apply -f -
    '';
  };

  containerOptions = {
    image = mkOption {type = types.str;};
    pull = mkOption {
      type = types.enum ["missing" "newer"];
      default = "missing";
      description = "newer reproduces podman --pull=newer (Always).";
    };
    cmd = mkOption {
      type = types.listOf types.str;
      default = [];
    };
    entrypoint = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "Entrypoint override (podman --entrypoint); prefer cmd.";
    };
    env = mkOption {
      type = types.attrsOf types.str;
      default = {};
      description = "Non-secret environment. Overrides envFiles on conflict.";
    };
    ports = mkOption {
      type = types.listOf (types.submodule {
        options = {
          containerPort = mkOption {type = types.port;};
          hostPort = mkOption {
            type = types.nullOr types.port;
            default = null;
            description = "Host port to publish (needs hostNetwork = false, portmap CNI).";
          };
          hostIP = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = ''"127.0.0.1" keeps the listener on loopback, like podman -p 127.0.0.1:x:y.'';
          };
          protocol = mkOption {
            type = types.enum ["TCP" "UDP"];
            default = "TCP";
          };
        };
      });
      default = [];
    };
    volumes = mkOption {
      type = types.listOf types.str;
      default = [];
      description = ''Bind mounts as "host:container[:ro]" (podman syntax).'';
    };
    tmpfs = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "In-memory mount points (podman --tmpfs), for a read-only rootfs.";
    };
    limits = mkOption {
      type = types.attrsOf types.str;
      default = {};
      description = ''resources.limits, e.g. { memory = "2Gi"; cpu = "1"; }.'';
    };
    readinessCmd = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "exec readiness probe (empty = none).";
    };
    readinessHttpGet = mkOption {
      type = types.nullOr types.attrs;
      default = null;
      description = ''
        httpGet readiness probe, e.g. { path = "/ping"; port = 8787; host = "127.0.0.1"; }.
        Preferred over readinessCmd when the image ships no HTTP client (the
        kubelet performs the GET itself). `host = "127.0.0.1"` is mandatory on a
        hostNetwork pod whose app binds the host loopback: without it the
        kubelet dials the node IP, the firewall drops it and the pod never
        becomes ready.
      '';
    };
    containerSecurityContext = mkOption {
      type = types.attrs;
      default = {};
      description = "Raw container securityContext.";
    };
  };
in {
  options.services.k3sApps = mkOption {
    default = {};
    description = "In-cluster Deployments declared in Nix (replaces rootful podman).";
    type = types.attrsOf (types.submodule ({name, ...}: {
      options = containerOptions // {
        namespace = mkOption {
          type = types.str;
          default = name;
        };
        envFiles = mkOption {
          type = types.listOf (types.either types.str types.path);
          default = [];
          description = "sops-rendered env files -> Secret <name>-env + envFrom.";
        };
        hostNetwork = mkOption {
          type = types.bool;
          default = true;
        };
        hostPID = mkOption {
          type = types.bool;
          default = false;
          description = ''
            Share the host PID namespace. Only for an app that classifies its
            own callers by looking up the peer process in /proc: from inside a
            private PID namespace every local caller is invisible, which such
            an app reads as "not the operator".
          '';
        };
        extraContainers = mkOption {
          type = types.listOf types.attrs;
          default = [];
          description = "Sidecar containers (raw attrs): a name plus any key of this submodule.";
        };
        podSecurityContext = mkOption {
          type = types.attrs;
          default = {};
        };
        annotations = mkOption {
          type = types.attrsOf types.str;
          default = {};
          description = "Pod annotations; put a config hash here to force a restart on config change.";
        };
        terminationGracePeriodSeconds = mkOption {
          type = types.int;
          default = 20;
        };
            labels = mkOption {
          type = types.attrsOf types.str;
          default = {};
          description = ''
            Extra labels on the Deployment, e.g. sablierapp.dev/enable +
            sablierapp.dev/group when Sablier (services/sablier, kubernetes
            provider) must scale it to zero. Not part of the selector.
          '';
        };
        replicas = mkOption {
          type = types.int;
          default = 1;
          description = "Initial replica count (Sablier takes over when the labels are set).";
        };
        after = mkOption {
          type = types.listOf types.str;
          default = [];
        };
      };
    }));
  };

  config = lib.mkIf (cfg != {}) {
    services.k3s.manifests = lib.mapAttrs (name: app: {
      target = "${name}.yaml";
      content = mkManifest name app;
    }) cfg;

    systemd.services = lib.mapAttrs' (name: app:
      lib.nameValuePair "k3s-app-${name}" (mkSecretUnit name app)) (
      lib.filterAttrs (_: app: app.envFiles != []) cfg
    );
  };
}
