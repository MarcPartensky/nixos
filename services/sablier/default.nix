# Sablier: start a workload on the first request, stop it once the session
# expires. Kept for the rarely used web services of tower, which otherwise hold
# RAM and a slice of CPU all day for a handful of visits a week.
#
# Two halves, both declarative:
#
#   1. the daemon (Go, package.nix next door), one systemd unit, `podman`
#      provider: it starts and stops the rootful OCI containers through
#      unix:///run/podman/podman.sock. The `systemd` provider is NOT used: it
#      needs an [X-Sablier] section inside every managed unit, which the NixOS
#      unit generator cannot express, and it needs root on the system bus.
#
#   2. the Traefik middleware that fronts them. The plugin is vendored by Nix
#      (fetchFromGitHub below) and loaded by the intra proxy as a LOCAL plugin,
#      so nothing is downloaded at runtime and the store path is pinned.
#
# Migrating one service is three edits:
#
#   a. its container carries the labels
#        labels = { "sablier.enable" = "true"; "sablier.group" = "<group>"; };
#      (a container without the labels is never stopped, and must never be
#      fronted: Sablier answers 500 for an unknown group and the plugin does
#      not fail open)
#   b. it is listed in services.sablier.frontedServices: the middleware
#      `sablier-<group>` is declared and attached to its routers, plus a router
#      for its public host on the loopback entry point when it is published by
#      Pangolin;
#   c. if Pangolin publishes it, its newt target moves to that entry point AND
#      its healthcheck is turned off: a healthcheck would wake the service every
#      30 s, forever, which defeats the whole point.
#
# Both paths end on the same backend: the tailnet name goes through the
# `websecure` router of the intra proxy, the public name goes through the
# loopback `web` router added below (newt runs on this host, so plain HTTP on
# 127.0.0.1 is enough and no certificate is involved).
{ config, lib, options, pkgs, ... }:
let
  cfg = config.services.sablier;
  # Assigning into services.k3s only compiles when the k3s module is imported.
  hasK3s = options.services ? k3s;

  pluginName = "github.com/sablierapp/sablier-traefik-plugin";
  plugin = pkgs.fetchFromGitHub {
    owner = "sablierapp";
    repo = "sablier-traefik-plugin";
    # `pluginVersion` already carries the `v` of the tag: prefixing it again
    # gives `vv1.5.1`, a 404 on the archive URL (hit on 05/12/2026, first time
    # the daemon was actually enabled).
    rev = cfg.pluginVersion;
    hash = "sha256-LYKSPAen7ODEoWHbiksHxqRZtiRxjrIlicPRoZm22sU=";
  };

  # Seed for the capi theme (the capybara runner) at daemon start: a REAL file,
  # since Sablier refuses a store symlink ("path escapes from parent"). The seed
  # is only used when the theme is absent: once `sablier-theme-sync` has
  # generated it from the live game, a switch must not put the older seed back
  # (both daemons would then serve it until the next timer tick).
  capiCopy = pkgs.writeShellScript "sablier-capi-theme-copy" ''
    set -eu
    install -d -m 0755 /etc/sablier/themes
    rm -f /etc/sablier/themes/dino.html
    if [ ! -f /etc/sablier/themes/capi.html ]; then
      install -m 0644 ${./themes/capi.html} /etc/sablier/themes/capi.html
    fi
  '';

  # The waiting theme is GENERATED from the live game page
  # (themes/sync-waiting-theme.py, see the comment at the top of that file). A
  # hand-kept copy of the page went stale and every door kept serving the
  # previous game while the app had moved on (measured 09/12/2026). The static
  # copy above is now only the SEED used when the app is unreachable.
  #
  # A daemon restart is the only way to pick up a new theme (Sablier reads the
  # folder once at startup), and a restart closes every open door and stops what
  # Sablier started. So the sync defers the restart while a door is open and
  # retries on the next tick: the theme changes within one tick of the last
  # session ending, never under someone.
  gameUrl = "http://127.0.0.1:8917/"; # Capybara Runner k3s pod (services/capybara)
  themeSync = pkgs.writeShellScript "sablier-theme-sync" ''
    set -eu
    theme=/etc/sablier/themes/capi.html
    stamp=/run/sablier-theme/applied
    ${pkgs.coreutils}/bin/install -d -m 0755 /run/sablier-theme
    rc=0
    out=$(${pkgs.python3}/bin/python3 ${./themes/sync-waiting-theme.py} \
      --source ${gameUrl} --out "$theme") || rc=$?
    case "$rc" in
      0) echo "$out" ;;
      3) echo "theme-sync: game page unreachable, keeping the current theme" ;;
      *) echo "theme-sync: refused to build the theme: $out" >&2; exit 1 ;;
    esac
    want=$(${pkgs.coreutils}/bin/sha256sum "$theme" | ${pkgs.coreutils}/bin/cut -d' ' -f1)
    have=$(cat "$stamp" 2>/dev/null || true)
    if [ "$have" = "$want" ]; then exit 0; fi
    # First run after a boot: the daemons were started after the theme was
    # copied, so they already serve it. Just remember where we stand.
    if [ -z "$have" ]; then echo "$want" > "$stamp"; exit 0; fi
    if ${pkgs.podman}/bin/podman ps --filter label=sablier.enable --format '{{.Status}}' 2>/dev/null | ${pkgs.gnugrep}/bin/grep -qi up; then
      echo "theme-sync: theme changed, a container door is open, restart deferred"
      exit 0
    fi
    if ${pkgs.systemd}/bin/systemctl list-units --type=service --state=active --no-legend --no-pager 2>/dev/null | ${pkgs.gnugrep}/bin/grep -qE -- '-sablier\.service'; then
      echo "theme-sync: theme changed, a systemd door is open, restart deferred"
      exit 0
    fi
    for u in sablier.service sablier-systemd.service sablier-kubernetes.service; do
      ${pkgs.systemd}/bin/systemctl try-restart "$u" >/dev/null 2>&1 || true
    done
    echo "$want" > "$stamp"
    echo "theme-sync: theme changed, waiting pages reloaded"
  '';

  # Backend names known to the intra proxy: the middleware can only be attached
  # to routers that exist, and the loopback router points at the `services.<n>`
  # entry generated from this file.
  intraNames = builtins.attrNames (import ../../modules/intra-hosts.nix);

  # `<name>` -> service description, with the group defaulting to the name.
  fronted = lib.mapAttrs (
    name: svc: svc // { group = if svc.group == null then name else svc.group; }
  ) cfg.frontedServices;

  # One middleware per group, even when several services share it.
  groups = lib.foldl' (acc: svc: acc // { ${svc.group} = svc; }) { } (lib.attrValues fronted);

  # Same shape for the systemd provider instance (see `systemd` below). Its
  # middlewares carry a distinct `sablier-sd-` prefix: they point at ANOTHER
  # sablier process, and the two group namespaces are independent.
  sdFronted = lib.mapAttrs (
    name: svc: svc // { group = if svc.group == null then name else svc.group; }
  ) cfg.systemdFrontedServices;
  sdGroups = lib.foldl' (acc: svc: acc // { ${svc.group} = svc; }) { } (lib.attrValues sdFronted);

  # kubernetes-provider instance: the attribute name IS the group, since these
  # workloads are keyed by the label of their Deployment.
  kubeFronted = cfg.kubernetesFrontedServices;

  # Config of the THIRD instance, which drives k3s Deployments.
  #
  # The kubernetes provider of Sablier 1.22 ONLY supports IN-CLUSTER
  # credentials (docs, "Limitations": "Sablier must run as a pod in the cluster
  # it manages: it only uses in-cluster credentials"), so a kubeconfig in
  # KUBECONFIG is silently ignored. The daemon here is a host unit, but the
  # mechanism client-go implements is just three files plus two env vars: this
  # script materialises them, and the unit bind-mounts the directory where
  # client-go looks for them (see BindReadOnlyPaths).
  #
  # The directory is NOT /var/run/secrets/kubernetes.io/serviceaccount directly:
  # that tree is rewritten by activations (sops-install-secrets prunes
  # /run/secrets), which deleted the token under a running daemon. It lives in
  # /var/lib instead, out of reach of an activation, and the bind mount puts it
  # where the library expects it.
  kubeCreds = pkgs.writeShellScript "sablier-k8s-credentials" ''
    set -eu
    dir=${cfg.kubernetes.credentialsDir}
    install -d -m 0700 "$dir"
    kc=${config.services.k3s.package}/bin/k3s
    # The ServiceAccount comes from the manifest applied by k3s itself, which
    # may still be pending when this unit starts: wait for it, the unit then
    # keeps restarting gently instead of dying on a race.
    for _ in $(seq 1 60); do
      $kc kubectl -n sablier-system get serviceaccount sablier >/dev/null 2>&1 && break
      sleep 2
    done
    # A long-lived bound token (10 years): no legacy service-account-token
    # Secret, which upstream Kubernetes deprecates.
    $kc kubectl -n sablier-system create token sablier --duration=87600h \
      | tr -d '\n' > "$dir/token.tmp"
    # CA of the API server, read from the admin kubeconfig (no hardcoded path
    # into /var/lib/rancher: k3s may relocate its PKI).
    $kc kubectl --kubeconfig ${toString cfg.kubernetes.kubeconfig} config view --raw \
      -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' \
      | ${pkgs.coreutils}/bin/base64 -d > "$dir/ca.crt"
    printf 'sablier-system' > "$dir/namespace"
    chmod 0600 "$dir"/*
    # Last, atomically: the daemon reads this file to rotate its token.
    mv -f "$dir/token.tmp" "$dir/token"
  '';

  kubeConfigFile = pkgs.writeText "sablier-kubernetes.yaml" ''
    provider:
      name: kubernetes
      auto-stop-on-startup: true
      auto-stop-externally-started: true
      kubernetes:
        # wait for the ready replicas only: the workload's own readinessProbe
        # already covers the HTTP surface, no need to wait for Endpoints
        readiness: replicas
    server:
      port: ${toString cfg.kubernetes.port}
    sessions:
      default-duration: ${cfg.kubernetes.sessionDuration}
      expiration-interval: 20s
    logging:
      level: ${cfg.logLevel}
    strategy:
      dynamic:
        show-details-by-default: true
        default-theme: capi
        default-refresh-frequency: 5s
  '';

  # Router entries of one fronted set: the middleware is attached to the two
  # routers the intra proxy already generates from modules/intra-hosts.nix,
  # plus a plain-HTTP loopback router for the public host when Pangolin
  # publishes it (newt runs on this host, so no TLS is involved there).
  routersFor =
    prefix: set:
    lib.mapAttrsToList (
      name: svc:
      lib.optionalAttrs (svc.wakeIntra or true) {
        "${name}-local".middlewares = [ "${prefix}${svc.group}" ];
        "${name}-intra".middlewares = [ "${prefix}${svc.group}" ];
      }
      // lib.optionalAttrs (svc.publicHost != null) {
        "${name}-pangolin" = {
          rule = "Host(`${svc.publicHost}`)";
          entryPoints = [ "web" ];
          service = name;
          middlewares = [ "${prefix}${svc.group}" ];
        };
      }
    ) set;

  # Routers and backends of the kubernetes instance: the workload is a k3s
  # NodePort, so the router carries its own inline service (no intra-hosts.nix
  # entry to attach to).
  kubeRouters = lib.mapAttrsToList (
    group: svc:
    lib.optionalAttrs (svc.publicHost != null) {
      "sablier-kube-${group}" = {
        rule = "Host(`${svc.publicHost}`)";
        entryPoints = [ "web" ];
        service = "kube-${group}";
        middlewares = lib.optional svc.wake "sablier-kube-${group}";
      };
    }
    // lib.optionalAttrs (svc.intraName != null && svc.wake) {
      # Merged into the routers the intra proxy already declares for this name:
      # https://<name> and https://<name>.intra.marcpartensky.com both wake the
      # workload. Both names, not just one: traefik-intra declares a `-local`
      # (Host: <name>, tailnet, internal CA) and an `-intra` (Host:
      # <name>.intra.marcpartensky.com, LE wildcard) router, and the short name
      # is the one actually typed.
      "${svc.intraName}-intra".middlewares = [ "sablier-kube-${group}" ];
      "${svc.intraName}-local".middlewares = [ "sablier-kube-${group}" ];
    }
  ) kubeFronted;

  kubeBackends = lib.mapAttrs' (
    group: svc:
    lib.nameValuePair "kube-${group}" {
      loadBalancer.servers = [ { url = svc.target; } ];
    }
  ) kubeFronted;

  configFile = pkgs.writeText "sablier.yaml" ''
    provider:
      name: ${cfg.provider}
      auto-stop-on-startup: true
      # A container started by its own systemd unit (at boot, or by hand) is
      # stopped again: the zero state is what the RAM budget assumes.
      auto-stop-externally-started: ${lib.boolToString cfg.stopExternallyStarted}
      podman:
        uri: unix:///run/podman/podman.sock
    server:
      port: ${toString cfg.port}
    sessions:
      default-duration: ${cfg.sessionDuration}
      expiration-interval: 20s
    logging:
      level: ${cfg.logLevel}
    strategy:
      dynamic:
        show-details-by-default: true
        default-theme: capi
        default-refresh-frequency: 5s
  '';

  # Config of the SECOND instance, which drives systemd units instead of
  # containers: Sablier has exactly ONE provider per process, so a service that
  # is not a container cannot share the daemon above.
  sdConfigFile = pkgs.writeText "sablier-systemd.yaml" ''
    provider:
      name: systemd
      # NEITHER auto-stop here, deliberately. The workload of this instance is
      # marc's remote desktop: a unit left running without a session (started by
      # hand, or restarted by switch-to-configuration when its definition
      # changed) must NOT be killed under him. The zero state still holds on its
      # own: the door is inactive at boot, and a door that was started closes
      # again when its session expires.
      auto-stop-on-startup: false
      auto-stop-externally-started: false
      systemd:
        # Server-side pre-filter: only the door units are listed and watched,
        # so Sablier does not inspect every unit of the machine every 10 s.
        unit-patterns:
          - "*-sablier.service"
    server:
      port: ${toString cfg.systemd.port}
    sessions:
      default-duration: ${cfg.systemd.sessionDuration}
      expiration-interval: 20s
    logging:
      level: ${cfg.logLevel}
    strategy:
      dynamic:
        show-details-by-default: true
        default-theme: capi
        default-refresh-frequency: 5s
  '';
in
{
  options.services.sablier = {
    enable = lib.mkEnableOption "Sablier, start containers on demand and stop them when idle";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ./package.nix { go = pkgs.go_1_27; };
      defaultText = lib.literalExpression "pkgs.callPackage ./package.nix { go = pkgs.go_1_27; }";
      description = "Sablier package to use.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 10000;
      description = ''
        Port of the Sablier API. Sablier has no bind-address option, it always
        listens on every interface, so the unit is restricted to the loopback
        with IPAddressAllow/IPAddressDeny: only the local proxy can call it.
      '';
    };

    provider = lib.mkOption {
      type = lib.types.enum [ "podman" "docker" "systemd" ];
      default = "podman";
      description = "Container runtime Sablier drives. tower runs rootful podman.";
    };

    sessionDuration = lib.mkOption {
      type = lib.types.str;
      default = "5m";
      example = "30m";
      description = "Idle time before a started container is stopped again.";
    };

    stopExternallyStarted = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Keep stopping managed containers that are running but were not started
        by Sablier (its own systemd unit starts them at boot). Turn this off to
        be able to debug a container by hand without Sablier killing it.
      '';
    };

    logLevel = lib.mkOption {
      type = lib.types.enum [ "error" "warn" "info" "debug" ];
      default = "info";
      description = "Verbosity of the Sablier logs (journald).";
    };

    pluginVersion = lib.mkOption {
      type = lib.types.str;
      default = "v1.5.1";
      description = ''
        Version of the Traefik plugin loaded by the intra proxy. v1.5.1 is the
        documented one for Traefik 3.6+; tower runs 3.7.13.
      '';
    };

    front = {
      port = lib.mkOption {
        type = lib.types.port;
        default = 9080;
        description = ''
          Loopback-only HTTP entry point of the intra proxy, used as the front
          of the migrated services. The Pangolin (newt) target of a migrated
          service points here instead of at the container port.
        '';
      };

      failOpen = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Let a request through when Sablier itself is unreachable. Keeps a
          running service reachable when the daemon is down, at the price of a
          502 instead of the waiting page when the container is stopped.
        '';
      };
    };

    frontedServices = lib.mkOption {
      default = { };
      description = ''
        Services to put behind Sablier, keyed by their name in
        modules/intra-hosts.nix. Only list a service whose container carries
        the `sablier.enable` / `sablier.group` labels.
      '';
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            group = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "sablier.group of the container, defaults to the attribute name.";
            };

            displayName = lib.mkOption {
              type = lib.types.str;
              description = "Name shown on the waiting page.";
            };

            sessionDuration = lib.mkOption {
              type = lib.types.str;
              default = cfg.sessionDuration;
              description = "Idle time before this service is stopped again.";
            };

            publicHost = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              example = "cv.marcpartensky.com";
              description = ''
                Host published by Pangolin, if any. Adds the loopback router
                newt must target; leave null for a tailnet-only service.
              '';
            };

            wakeIntra = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = ''
                Attach the waiting page to the tailnet names too
                (`https://<name>` and `<name>.intra.marcpartensky.com`). Turn it
                off for a service that must answer a NATIVE client on the
                tailnet: the plugin holds the request to serve the waiting page
                while it starts the container, which an app sees as a broken
                backend, not as a page to reload. The public host stays guarded
                either way.
              '';
            };
          };
        }
      );
    };
    # Second instance, for services that are SYSTEMD UNITS and not containers
    # (a remote desktop, an agent, anything that cannot be `podman run`). Sablier
    # takes exactly one provider per process, hence a separate daemon; it talks
    # to the system D-Bus and must run as root.
    #
    # Opting a unit in is done IN THE UNIT FILE, not in this option set:
    #
    #   [X-Sablier]
    #   Enable=true
    #   Group=kasm
    #
    # (bare, capitalized keys: Sablier parses that section itself; `ini` is
    # case-sensitive, so `sablier.enable` is silently ignored).
    systemd = {
      port = lib.mkOption {
        type = lib.types.port;
        default = 10001;
        description = "Port of the systemd-provider instance (loopback only, like the podman one).";
      };

      sessionDuration = lib.mkOption {
        type = lib.types.str;
        default = "15m";
        description = "Idle time before a unit fronted by the systemd instance is stopped again.";
      };
    };

    systemdFrontedServices = lib.mkOption {
      default = { };
      description = ''
        Services carried by the systemd-provider instance, keyed by their name in
        modules/intra-hosts.nix. Only list a service whose unit carries the
        [X-Sablier] section with `Enable=true` and the same `Group`.
      '';
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            group = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "Group of the [X-Sablier] section, defaults to the attribute name.";
            };

            unit = lib.mkOption {
              type = lib.types.str;
              example = "kasmvnc-sablier.service";
              description = ''
                The unit of the group, i.e. the one whose file carries the
                [X-Sablier] section. It is NOT started here: the daemon only
                orders after it, which is what keeps systemd from unloading it
                (see the comment in config).
              '';
            };

            displayName = lib.mkOption {
              type = lib.types.str;
              description = "Name shown on the waiting page.";
            };

            sessionDuration = lib.mkOption {
              type = lib.types.str;
              default = cfg.systemd.sessionDuration;
              description = "Idle time before this service is stopped again.";
            };

            publicHost = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              example = "kasm.marcpartensky.com";
              description = ''
                Host published by Pangolin, if any. Adds the loopback router
                newt must target; leave null for a tailnet-only service.
              '';
            };
          };
        }
      );
    };
    # Third instance, for workloads that live in k3s. Sablier takes exactly one
    # provider per process, so the kubernetes provider gets its own daemon; it
    # runs on the host with the k3s admin kubeconfig and scales the Deployments
    # carrying the `sablierapp.dev/enable: "true"` label.
    #
    # Opting a workload in is done IN ITS MANIFEST (deploy/*.yaml of its repo):
    #
    #   metadata.labels:
    #     sablierapp.dev/enable: "true"
    #     sablierapp.dev/group: capi
    #
    # Unlike the other two instances these services are NOT in
    # modules/intra-hosts.nix: the router is generated here, from `target`,
    # because the backend is a k3s NodePort and not a tailnet service.
    kubernetes = {
      port = lib.mkOption {
        type = lib.types.port;
        default = 10002;
        description = "Port of the kubernetes-provider instance (loopback only).";
      };

      sessionDuration = lib.mkOption {
        type = lib.types.str;
        default = "15m";
        description = "Idle time before a Deployment fronted by the kubernetes instance is scaled back to zero.";
      };

      kubeconfig = lib.mkOption {
        type = lib.types.path;
        default = "/etc/rancher/k3s/k3s.yaml";
        description = "Kubeconfig of the cluster the provider drives (k3s admin on this host).";
      };

      credentialsDir = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/sablier-kubernetes/credentials";
        description = ''
          Where the in-cluster credentials (token, ca.crt, namespace) are
          written. The unit bind-mounts it over
          /var/run/secrets/kubernetes.io/serviceaccount, the only path the
          kubernetes client library reads; keeping the files here instead of
          letting them live in /run protects them from the prunes an
          activation performs under /run/secrets.
        '';
      };
    };

    kubernetesFrontedServices = lib.mkOption {
      default = { };
      description = ''
        k3s workloads behind Sablier, keyed by their group (the
        `sablierapp.dev/group` label of the Deployment). `target` is where the
        intra proxy forwards once the group is ready, usually the NodePort of
        the workload's Service.
      '';
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            target = lib.mkOption {
              type = lib.types.str;
              example = "http://127.0.0.1:30913";
              description = "Backend the proxy forwards to, once Sablier reports the group ready.";
            };

            wake = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = ''
                Attach the Sablier middleware to this workload's routers. Set it
                to false when `target` is no longer the k3s workload but an
                always-on process (Capi's dev loop: the domain serves the working
                tree, so there is nothing to wake and no waiting page to show).
              '';
            };

            displayName = lib.mkOption {
              type = lib.types.str;
              description = "Name shown on the waiting page.";
            };

            sessionDuration = lib.mkOption {
              type = lib.types.str;
              default = cfg.kubernetes.sessionDuration;
              description = "Idle time before this workload is scaled back to zero.";
            };

            publicHost = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              example = "capi.marcpartensky.com";
              description = ''
                Host published by Pangolin, if any. Adds the loopback router
                newt must target; leave null for a tailnet-only workload.
              '';
            };

            intraName = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              example = "jellyfin";
              description = ''
                Name in modules/intra-hosts.nix, when the workload also answers
                on the tailnet. The middleware is attached to the `<name>-intra`
                router the intra proxy already generates, so https://<name>
                wakes the workload too; the entry must point at the host port
                the pod binds (hostNetwork).
              '';
            };
          };
        }
      );
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.all (n: lib.elem n intraNames) (
          lib.attrNames cfg.frontedServices ++ lib.attrNames cfg.systemdFrontedServices
        );
        message = ''
          services.sablier frontedServices/systemdFrontedServices lists a name that is not in
          modules/intra-hosts.nix, so the intra proxy has no router to attach
          the middleware to. Known names: ${lib.concatStringsSep ", " intraNames}
        '';
      }
      {
        assertion = lib.all (s: s.publicHost != null -> lib.hasSuffix "marcpartensky.com" s.publicHost) (
          lib.attrValues cfg.frontedServices
          ++ lib.attrValues cfg.systemdFrontedServices
          ++ lib.attrValues cfg.kubernetesFrontedServices
        );
        message = "services.sablier frontedServices/systemdFrontedServices/kubernetesFrontedServices.publicHost must be a marcpartensky.com host.";
      }
      {
        # An intraName that is not in intra-hosts.nix would attach the
        # middleware to a router nobody declares: the service would be
        # unreachable and Traefik would keep a dangling reference.
        assertion = lib.all (n: lib.elem n intraNames) (
          lib.map (s: s.intraName) (
            lib.filter (s: s.intraName != null) (lib.attrValues cfg.kubernetesFrontedServices)
          )
        );
        message = ''
          services.sablier kubernetesFrontedServices.intraName must be a name of
          modules/intra-hosts.nix. Known names: ${lib.concatStringsSep ", " intraNames}
        '';
      }
    ];

    # Capi waiting theme (the capybara runner), read at Sablier startup from the default
    # --strategy.dynamic.custom-themes-path (/etc/sablier/themes). Both
    # instances (podman + systemd) run on this host, so one file serves all.
    # Real file copy at service start: environment.etc only makes a symlink
    # into the store, and Sablier skips symlinks escaping the parent
    # ("path escapes from parent"), so the theme would never load.
    systemd.tmpfiles.rules = [
      "d /etc/sablier/themes 0755 root root - -"
      # BindReadOnlyPaths of sablier-kubernetes fails when its source is
      # missing, and it is set up before ExecStartPre runs: the directory has
      # to exist at activation time, not when the credentials are written.
      "d ${cfg.kubernetes.credentialsDir} 0700 root root - -"
    ];

    # Keep the waiting page on the CURRENT game: regenerate the theme from the
    # app page and, once no door is open, restart the daemons that read it.
    # A timer rather than a switch because the game is deployed from its own
    # repo (k3s pod), not from this flake: nothing here fires when it changes.
    systemd.services.sablier-theme-sync = {
      description = "Regenerate the Sablier waiting theme from the live game";
      after = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        User = "root";
        Group = "root";
        ExecStart = themeSync;
      };
    };

    systemd.timers.sablier-theme-sync = {
      description = "Check the Capybara page for a new waiting theme";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5min";
        OnUnitActiveSec = "15min";
      };
    };

    systemd.services.sablier = {
      description = "Sablier, start containers on demand and stop them when idle";
      wantedBy = [ "multi-user.target" ];
      wants = [ "podman.socket" "network-online.target" ];
      after = [ "podman.socket" "network-online.target" ];
      # Sablier reads the theme folder once, at startup: a theme that changed in
      # the repo must restart the daemon, otherwise every door keeps serving the
      # previous waiting page (the exact failure of 09/12/2026).
      restartTriggers = [ ./themes/capi.html ./themes/sync-waiting-theme.py ];

      serviceConfig = {
        ExecStartPre = "+${capiCopy}";
        ExecStart = "${cfg.package}/bin/sablier start --configFile ${configFile}";
        Restart = "on-failure";
        RestartSec = 5;
        # root: /run/podman/podman.sock belongs to the rootful podman, and the
        # systemd provider needs org.freedesktop.systemd1.manage-units.
        User = "root";
        Group = "root";
        NoNewPrivileges = true;

        # The API starts and stops containers and cannot bind to a single
        # address: restrict the whole unit to the loopback. The tailnet and the
        # ygg mesh are trusted interfaces for the firewall, so without this
        # every node of both meshes could stop tower's containers.
        IPAddressAllow = "localhost";
        IPAddressDeny = "any";
      };
    };

    # Second instance: the same daemon, `systemd` provider. Only declared when
    # at least one service is fronted by it, so a host without systemd-fronted
    # services keeps a single sablier process.
    systemd.services.sablier-systemd = lib.mkIf (cfg.systemdFrontedServices != { }) {
      description = "Sablier (systemd provider), start units on demand and stop them when idle";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      # `After` on the doors is NOT cosmetic and does NOT start them: it is what
      # keeps systemd from unloading them. Measured 05/12/2026: a unit present
      # on disk but never referenced is absent from ListUnits, so Sablier sees
      # no group at all (`group kasm not found`, available_groups=[]), and even
      # `systemctl show` (which prints LoadState=loaded) does not pin it: the
      # next daemon-reload garbage-collects it. A unit that another loaded unit
      # orders after stays loaded while that unit lives.
      after =
        [ "network-online.target" "dbus.service" ]
        ++ lib.map (svc: svc.unit) (lib.attrValues cfg.systemdFrontedServices);
      restartTriggers = [ ./themes/capi.html ./themes/sync-waiting-theme.py ];

      serviceConfig = {
        ExecStartPre = "+${capiCopy}";
        ExecStart = "${cfg.package}/bin/sablier start --configFile ${sdConfigFile}";
        Restart = "on-failure";
        RestartSec = 5;
        # root: org.freedesktop.systemd1.manage-units on the SYSTEM bus.
        User = "root";
        Group = "root";
        NoNewPrivileges = true;

        # Same reasoning as the podman instance: the HTTP API starts and stops
        # units and cannot bind to one address, so the unit only reaches the
        # loopback (the D-Bus socket is a unix socket, unaffected).
        IPAddressAllow = "localhost";
        IPAddressDeny = "any";
      };
    };

    # Third instance: the same daemon, `kubernetes` provider, for the workloads
    # running in k3s. Only declared when at least one workload is fronted by it.
    systemd.services.sablier-kubernetes = lib.mkIf (cfg.kubernetesFrontedServices != { }) {
      description = "Sablier (kubernetes provider), scale k3s workloads on demand";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" "k3s.service" ];
      after = [ "network-online.target" "k3s.service" ];
      restartTriggers = [ ./themes/capi.html ./themes/sync-waiting-theme.py ];

      environment = {
        # client-go's InClusterConfig reads these two variables and then the
        # token/CA files written by ExecStartPre (see kubeCreds above).
        KUBERNETES_SERVICE_HOST = "127.0.0.1";
        KUBERNETES_SERVICE_PORT = "6443";
      };

      serviceConfig = {
        ExecStartPre = [
          "+${capiCopy}"
          "+${kubeCreds}"
        ];
        ExecStart = "${cfg.package}/bin/sablier start --configFile ${kubeConfigFile}";
        Restart = "on-failure";
        RestartSec = 5;
        # client-go only reads /var/run/secrets/kubernetes.io/serviceaccount.
        # Rather than writing there (an activation prunes /run/secrets), the
        # stable directory is mounted at that path inside this unit only.
        BindReadOnlyPaths = [ "${cfg.kubernetes.credentialsDir}:/var/run/secrets/kubernetes.io/serviceaccount" ];
        # root: only root may read the k3s admin kubeconfig
        User = "root";
        Group = "root";
        NoNewPrivileges = true;

        # Same reasoning as the other instances: the HTTP API starts and stops
        # workloads and cannot bind to one address, so the unit only reaches the
        # loopback. The API server is reached over the loopback too (k3s
        # publishes 127.0.0.1:6443 in this kubeconfig).
        IPAddressAllow = "localhost";
        IPAddressDeny = "any";
      };
    };



    # ServiceAccount + RBAC the kubernetes provider authenticates with. Applied
    # by k3s itself (its manifests directory is watched by the addon
    # controller), so it is declarative and converges without a kubectl call in
    # the activation. The token is minted at daemon start by `kubeCreds`
    # (ExecStartPre), which is why no Secret object appears here.
    services.k3s.manifests.sablier-kubernetes = lib.mkIf (hasK3s && kubeFronted != { }) {
      target = "sablier-kubernetes.yaml";
      content = [
        {
          apiVersion = "v1";
          kind = "Namespace";
          metadata.name = "sablier-system";
        }
        {
          apiVersion = "v1";
          kind = "ServiceAccount";
          metadata = {
            name = "sablier";
            namespace = "sablier-system";
          };
        }
        {
          apiVersion = "rbac.authorization.k8s.io/v1";
          kind = "ClusterRole";
          metadata.name = "sablier";
          rules = [
            {
              apiGroups = [ "apps" ];
              resources = [ "deployments" "statefulsets" ];
              verbs = [ "get" "list" "watch" "patch" ];
            }
            {
              apiGroups = [ "apps" ];
              resources = [ "deployments/scale" "statefulsets/scale" ];
              # `patch` is the current path; get/update are the <=1.19 fallback.
              verbs = [ "patch" "get" "update" ];
            }
          ];
        }
        {
          apiVersion = "rbac.authorization.k8s.io/v1";
          kind = "ClusterRoleBinding";
          metadata.name = "sablier";
          roleRef = {
            apiGroup = "rbac.authorization.k8s.io";
            kind = "ClusterRole";
            name = "sablier";
          };
          subjects = [
            {
              kind = "ServiceAccount";
              name = "sablier";
              namespace = "sablier-system";
            }
          ];
        }
      ];
    };

    # ---- Traefik: plugin + middlewares -------------------------------------
    # The plugin is a local plugin: Traefik looks for its source in
    # <workingDirectory>/plugins-local/src/<moduleName>, and the NixOS module
    # sets the working directory to dataDir.
    services.traefik.staticConfigOptions = {
      experimental.localPlugins.sablier.moduleName = pluginName;
      entryPoints.web.address = "127.0.0.1:${toString cfg.front.port}";
      # Health endpoint of the front, at /ping on that entrypoint, answered by
      # Traefik itself BEFORE any router: a Pangolin target needs a healthcheck
      # that succeeds (a target with hcEnabled=false and a stale "unhealthy"
      # state is dropped from the server list, "no available server", met on
      # 05/12/2026). /ping must not go through the sablier middleware, otherwise
      # the probe would wake the workload every 30 s forever.
      ping.entryPoint = "web";
    };

    # The plugin source must sit in <dataDir>/plugins-local/src/<module> when
    # Traefik starts. Two traps met on 05/12/2026, first time the daemon was
    # enabled:
    #  1. a systemd.tmpfiles `L+` rule is NOT enough: it lands in 00-nixos.conf
    #     but the link never appears (Traefik creates the directory itself),
    #     so the manifest is missing and ALL plugins are disabled;
    #  2. the link cannot be created by the traefik user either: the parent
    #     directory is root:root, `ln` fails with EACCES, preStart exits 1 and
    #     the proxy goes to start-limit-hit (whole tailnet down).
    # Hence a root ExecStartPre ("+" prefix) that creates and hands over the
    # tree, then the link, idempotently.
    # NB: the nixpkgs traefik module hardcodes User=traefik (there is a
    # `group` option but no `user` one: reading it breaks the eval), so the
    # owner is spelled out.
    systemd.services.traefik.serviceConfig.ExecStartPre = lib.mkBefore [
      "+${pkgs.writeShellScript "traefik-sablier-plugin-link" ''
        set -eu
        root=${config.services.traefik.dataDir}/plugins-local
        install -d -m 0755 "$root/src/github.com/sablierapp"
        ln -sfn ${plugin} "$root/src/${pluginName}"
        chown -R traefik:${config.services.traefik.group} "$root"
      ''}"
    ];

    services.traefik.dynamicConfigOptions.http = {
      middlewares =
        lib.mapAttrs' (
          group: svc:
          lib.nameValuePair "sablier-${group}" {
            plugin.sablier = {
              sablierUrl = "http://127.0.0.1:${toString cfg.port}";
              group = group;
              sessionDuration = svc.sessionDuration;
              failOpen = cfg.front.failOpen;
              dynamic.displayName = svc.displayName;
            };
          }
        ) groups
        # One middleware per group of the systemd instance, pointing at ITS
        # daemon (10001) and not at the podman one.
        // lib.mapAttrs' (
          group: svc:
          lib.nameValuePair "sablier-sd-${group}" {
            plugin.sablier = {
              sablierUrl = "http://127.0.0.1:${toString cfg.systemd.port}";
              group = group;
              sessionDuration = svc.sessionDuration;
              failOpen = cfg.front.failOpen;
              dynamic.displayName = svc.displayName;
            };
          }
        ) sdGroups
        // lib.mapAttrs' (
          group: svc:
          lib.nameValuePair "sablier-kube-${group}" {
            plugin.sablier = {
              sablierUrl = "http://127.0.0.1:${toString cfg.kubernetes.port}";
              group = group;
              sessionDuration = svc.sessionDuration;
              failOpen = cfg.front.failOpen;
              dynamic.displayName = svc.displayName;
            };
          }
        ) kubeFronted;

      # Attached to the routers the intra proxy already generated (NixOS merges
      # the two definitions of the same router).
      routers = lib.mkMerge (
        routersFor "sablier-" fronted
        ++ routersFor "sablier-sd-" sdFronted
        ++ kubeRouters
      );

      services = lib.mkMerge [ kubeBackends ];
    };
  };
}