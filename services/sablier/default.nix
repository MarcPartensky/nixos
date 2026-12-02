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
    rev = "v${cfg.pluginVersion}";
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
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.all (n: lib.elem n intraNames) (lib.attrNames cfg.frontedServices);
        message = ''
          services.sablier.frontedServices lists a name that is not in
          modules/intra-hosts.nix, so the intra proxy has no router to attach
          the middleware to. Known names: ${lib.concatStringsSep ", " intraNames}
        '';
      }
      {
        assertion = lib.all (s: s.publicHost != null -> lib.hasSuffix "marcpartensky.com" s.publicHost) (
          lib.attrValues cfg.frontedServices
        );
        message = "services.sablier.frontedServices.publicHost must be a marcpartensky.com host.";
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

    # ---- Traefik: plugin + middlewares -------------------------------------
    # The plugin is a local plugin: Traefik looks for its source in
    # <workingDirectory>/plugins-local/src/<moduleName>, and the NixOS module
    # sets the working directory to dataDir.
    services.traefik.staticConfigOptions = {
      experimental.localPlugins.sablier.moduleName = pluginName;
      entryPoints.web.address = "127.0.0.1:${toString cfg.front.port}";
    };

    systemd.tmpfiles.rules = [
      "L+ ${config.services.traefik.dataDir}/plugins-local/src/${pluginName} - - - - ${plugin}"
    ];

    services.traefik.dynamicConfigOptions.http = {
      middlewares = lib.mapAttrs' (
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
      ) groups;

      # Attached to the routers the intra proxy already generated (NixOS merges
      # the two definitions of the same router).
      routers = lib.mkMerge (
        lib.mapAttrsToList (
          name: svc:
          {
            "${name}-local".middlewares = [ "sablier-${svc.group}" ];
            "${name}-intra".middlewares = [ "sablier-${svc.group}" ];
          }
          // lib.optionalAttrs (svc.publicHost != null) {
            # Plain HTTP, loopback only: newt (on this host) proxies the public
            # name here, and the request keeps its Host header.
            "${name}-pangolin" = {
              rule = "Host(`${svc.publicHost}`)";
              entryPoints = [ "web" ];
              service = name;
              middlewares = [ "sablier-${svc.group}" ];
            };
          }
        ) fronted
      );
    };
  };
}
