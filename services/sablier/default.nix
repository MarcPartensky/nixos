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
{ config, lib, pkgs, ... }:
let
  cfg = config.services.sablier;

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

  # Router entries of one fronted set: the middleware is attached to the two
  # routers the intra proxy already generates from modules/intra-hosts.nix,
  # plus a plain-HTTP loopback router for the public host when Pangolin
  # publishes it (newt runs on this host, so no TLS is involved there).
  routersFor =
    prefix: set:
    lib.mapAttrsToList (
      name: svc:
      {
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
        default-theme: hacker-terminal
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
        default-theme: hacker-terminal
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
          lib.attrValues cfg.frontedServices ++ lib.attrValues cfg.systemdFrontedServices
        );
        message = "services.sablier frontedServices/systemdFrontedServices.publicHost must be a marcpartensky.com host.";
      }
    ];

    systemd.services.sablier = {
      description = "Sablier, start containers on demand and stop them when idle";
      wantedBy = [ "multi-user.target" ];
      wants = [ "podman.socket" "network-online.target" ];
      after = [ "podman.socket" "network-online.target" ];

      serviceConfig = {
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

      serviceConfig = {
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
        ) sdGroups;

      # Attached to the routers the intra proxy already generated (NixOS merges
      # the two definitions of the same router).
      routers = lib.mkMerge (routersFor "sablier-" fronted ++ routersFor "sablier-sd-" sdFronted);
    };
  };
}
