# services/termix: Termix, the SSH/server panel (processes, systemd, docker),
# as a k3s Deployment scaled to zero by Sablier (services/sablier, provider
# `kubernetes`).
#
# Why it moved off podman: the panel is opened for a few minutes at a time and
# held ~385 MB of RSS while closed. A Sablier door wakes it on the first
# request and scales it back to 0 after `sessionDuration`.
#
# Shape copied from services/jellyfin and services/cage-firefox: the image is
# upstream's own (docker.io/termixssh/termix:latest-full, no rebuild), the data
# directory stays on the host (/var/lib/hermes/termix-data, the same
# db.sqlite.encrypted, .env and plugin-data the container used), and the pod
# binds the host port itself (hostNetwork), so the Sablier target and the
# intra-hosts backend stay 127.0.0.1:9160 exactly as before.
#
# uids: the entrypoint runs as root, chowns /app/html and /app/data, then drops
# to PUID/PGID. PUID is left at the image's own `node` ids (1000) so the chown
# of the frontend layer is a no-op: with hermes' 988 every file of that layer
# was copied up on each start and the pod took minutes to become ready, which
# is death for a scale-from-zero door.
{ config, lib, options, ... }:
let
  cfg = config.services.termix;
  storeVolume = {
    name = "store";
    hostPath = {
      path = "/nix/store";
      type = "Directory";
    };
  };
in
{
  options.services.termix = {
    enable = lib.mkEnableOption "Termix server panel (k3s pod, on demand)";

    port = lib.mkOption {
      type = lib.types.port;
      default = 9160;
      description = "Host port the panel binds (loopback is not enough under hostNetwork, the container listens on it directly).";
    };

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/hermes/termix-data";
      description = "Host directory holding db.sqlite.encrypted, .env, plugin-data and uploads.";
    };

    image = lib.mkOption {
      type = lib.types.str;
      # Pinned, not `latest-full`: a re-pull of a moving tag would swap the
      # panel under a sleeping pod without a visible change in the flake.
      default = "docker.io/termixssh/termix:26.12.0-full";
      description = "Termix image (upstream full variant: ssh, docker and systemd clients included).";
    };

    runAs = lib.mkOption {
      type = lib.types.int;
      default = 1000;
      description = ''
        uid/gid the panel runs as (PUID/PGID). The entrypoint runs as root,
        `chown -R`s /app/html and /app/data then drops to that uid, so keep the
        image's own `node` ids: any other value forces a copy-up of every file
        of the frontend layer on each start, which turned a 3 s wake into a
        5 minute one. 1000 also owns dataDir after the first start.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    services.k3s.manifests.termix = lib.mkIf (options.services ? k3s) {
      target = "termix.yaml";
      content = [
        {
          apiVersion = "v1";
          kind = "Namespace";
          metadata.name = "termix";
        }
        {
          apiVersion = "apps/v1";
          kind = "Deployment";
          metadata = {
            name = "termix";
            namespace = "termix";
            labels = {
              app = "termix";
              "sablierapp.dev/enable" = "true";
              "sablierapp.dev/group" = "termix";
            };
          };
          spec = {
            # Sablier owns the replica count: 0 asleep, 1 awake.
            replicas = 1;
            # hostNetwork: two pods cannot hold the same host port, a
            # RollingUpdate would deadlock in CrashLoop.
            strategy.type = "Recreate";
            selector.matchLabels.app = "termix";
            template = {
              metadata.labels.app = "termix";
              spec = {
                hostNetwork = true;
                dnsPolicy = "ClusterFirstWithHostNet";
                containers = [
                  {
                    name = "termix";
                    image = cfg.image;
                    imagePullPolicy = "IfNotPresent";
                    env = [
                      {
                        # The container binds the host port directly (no
                        # -p mapping under hostNetwork). 8080 is taken by
                        # winnie-dev on this host.
                        name = "PORT";
                        value = toString cfg.port;
                      }
                      {
                        name = "DATA_DIR";
                        value = "/app/data";
                      }
                      {
                        name = "PUID";
                        value = toString cfg.runAs;
                      }
                      {
                        name = "PGID";
                        value = toString cfg.runAs;
                      }
                    ];
                    ports = [
                      {
                        name = "http";
                        containerPort = cfg.port;
                        hostPort = cfg.port;
                      }
                    ];
                    # Read-only root filesystem: the entrypoint chowns /app/html
                    # (~3900 files) when it is writable, and every chown on an
                    # overlay layer copies the file up: that turned a wake into
                    # a 3+ minute pod. With the rootfs read-only the entrypoint
                    # takes its supported path (it detects /app/html is not
                    # writable, serves the frontend from a copy in /tmp) and the
                    # pod is serving in seconds. nginx already keeps every pid,
                    # temp and log path under /tmp/nginx.
                    securityContext.readOnlyRootFilesystem = true;
                    volumeMounts = [
                      {
                        name = "store";
                        mountPath = "/nix/store";
                        readOnly = true;
                      }
                      {
                        name = "data";
                        mountPath = "/app/data";
                      }
                      {
                        name = "tmp";
                        mountPath = "/tmp";
                      }
                    ];
                    # Sablier reports the group ready from the ready
                    # replicas: this probe is what makes the first request of
                    # a wake land on a serving panel.
                    readinessProbe = {
                      httpGet = {
                        path = "/";
                        port = cfg.port;
                        scheme = "HTTP";
                        # hostNetwork + loopback: the app is reachable on
                        # 127.0.0.1:9160, but the kubelet would dial the node IP
                        # (192.168.1.44:9160) and the host firewall drops it, so
                        # the probe never succeeds and the door never opens.
                        host = "127.0.0.1";
                      };
                      initialDelaySeconds = 5;
                      periodSeconds = 10;
                      timeoutSeconds = 3;
                      failureThreshold = 18;
                    };
                    resources = {
                      requests = {
                        cpu = "50m";
                        memory = "128Mi";
                      };
                      # 2 GiB, not 1: the first boot registers the whole plugin
                      # catalogue in one go and peaked past 1 GiB, so the pod was
                      # OOMKilled twice before settling (measured: restart count 2,
                      # lastState OOMKilled at 1Gi). Steady state is far below.
                      limits.memory = "2Gi";
                    };
                  }
                ];
                volumes = [
                  storeVolume
                  {
                    name = "data";
                    hostPath = {
                      path = cfg.dataDir;
                      type = "Directory";
                    };
                  }
                  {
                    name = "tmp";
                    emptyDir = { };
                  }
                ];
              };
            };
          };
        }
      ];
    };

    services.sablier.kubernetesFrontedServices.termix = {
      displayName = "Termix";
      publicHost = "termix.marcpartensky.com";
      intraName = "termix";
      target = "http://127.0.0.1:${toString cfg.port}";
      # A panel session is short; ten minutes of silence and the pod is gone.
      sessionDuration = "10m";
    };
  };
}
