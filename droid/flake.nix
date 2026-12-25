# Device-facing flake: the Nix-on-Droid configurations, and nothing else.
#
# Why this exists next to the system flake (`../flake.nix`):
# Nix fetches EVERY input of a flake before evaluating any output, so a device
# bootstrapping from `github:MarcPartensky/nixos` inherits the system flake's
# `path:` inputs (local projects: mnemo, typer, infra-atlas). Those paths only
# exist on tower, and a relative one is rejected outright:
#
#   error: lock file contains a mutable lock path './projects/mnemo'
#
# This flake depends on public git inputs only, so it can be fetched from a
# fresh Nix-on-Droid install (or any host) forever:
#
#   nix-on-droid -F 'github:MarcPartensky/nixos?dir=droid#tablet' switch
#
# The device names and their VPS loopback ports MUST stay in sync with the
# `permitlisten` entries of /root/.ssh/authorized_keys on rack (see
# profiles/nix-on-droid/hermes-access.nix and the nod-access module).
{
  description = "Nix-on-Droid devices (phone, tablet, phone2): relay ports and SSH access";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
  inputs.unstable.url = "github:NixOS/nixpkgs/nixos-unstable";
  inputs.nix-on-droid.url = "github:nix-community/nix-on-droid/master";

  # NB: datap (the tablet's sound-encrypted shell server) is a PRIVATE input and
  # deliberately NOT declared here. A flake fetches EVERY input before evaluating
  # ANY output, so a private input would break phone/phone2's on-device `just
  # droid` (public github fetch, no credentials). The tablet therefore lives in
  # the SYSTEM flake (../flake.nix, tower-only) as `nixOnDroidConfigurations.tablet`
  # and is deployed off-device with `just droid-tablet` (build + closure push).

  outputs = {
    self,
    nixpkgs,
    unstable,
    nix-on-droid,
  }: let
    mkNod = extraModules:
      nix-on-droid.lib.nixOnDroidConfiguration {
        # Same pkgs as the system flake: the one shipped by nix-on-droid itself,
        # not our nixpkgs (it is the one the app is built against).
        pkgs = import nix-on-droid.inputs.nixpkgs {system = "aarch64-linux";};
        extraSpecialArgs = {
          inputs = {inherit nixpkgs unstable nix-on-droid;};
        };
        modules = [../profiles/nix-on-droid/configuration.nix] ++ extraModules;
      };
  in {
    nixOnDroidConfigurations = {
      # Phone (Xiaomi 13T Pro): defaults, relay 2224, proxies 1081/1082.
      default = mkNod [];

      # Tablet: relay 2226, sshd published by wstunnel 2227, proxies 1083/1084.
      # Also a real mesh node: userspace tailscaled (no TUN on Android),
      # sshd on port 22 of its mesh IP via `tailscale serve`. Everything that
      # defines the tablet -- relay ports, userspace tailscale, real root over
      # ssh (rootSshd + rootAuthorizedKeys), the auto-rotation fix
      # (earlyBootScript), the declared Android apps, the wakelock (nod-power)
      # and the on-device uid/gid -- lives in tablet.nix, shared with the SYSTEM
      # flake's own `tablet` output. This PUBLIC variant carries NO datap
      # (private input); the system flake's tablet adds it, deployed via
      # `just droid-tablet`.
      tablet = mkNod [../profiles/nix-on-droid/tablet.nix];

      # Second phone: relay 2228, sshd published by wstunnel 2229, proxies 1085/1086.
      phone2 = mkNod [
        {
          nod-access = {
            relayPort = 2228;
            wsSshdPort = 2229;
            wsSocksPort = 1085;
            wsHttpPort = 1086;
          };
        }
      ];
    };
  };
}
