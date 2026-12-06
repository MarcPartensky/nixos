# Hermes Desktop on Linux: the Electron shell of the hermes-agent flake.
#
# The package is the flake input's `desktop` output: Nix builds the shell (no
# download at first launch) and it installs its own XDG entry
# (com.nousresearch.hermes.desktop) with a 1024px icon.
#
# The window runs as marc, so it CANNOT use the shared home
# /var/lib/hermes/.hermes as HERMES_HOME: the sealed install state belongs to
# hermes (.install.lock 0600) and every `hermes` started by marc dies with
# "install state is not writable by this user" (seen in desktop.log on
# 05/12/2026). That is why:
#   - HERMES_HOME points at marc's CLIENT home (/home/marc/.hermes): the app
#     owns its registry, its logs and its window state there;
#   - the agent side is reached over SSH: ~/.hermes/gateway-connections.json
#     (seeded in users/marc/home.nix) declares the tower agent as an ssh
#     connection to hermes@127.0.0.1, so the window spawns `hermes serve
#     --isolated` inside the SHARED home and tunnels to it. Exactly the model of
#     the Mac, whose registry holds the same kind of ssh connections.
# HERMES_DESKTOP_HERMES is the SYSTEM binary: it carries the managed-home fixer
# of services/hermes/default.nix, which the hermes build inside the upstream
# package does not have (upstream chmods the parent of a credential file to
# 0700 on every save).
{ lib, config, inputs, pkgs, ... }:
let
  cfg = config.my.hermesDesktop;
in
{
  options.my.hermesDesktop = {
    enable = lib.mkEnableOption "Hermes Desktop (Electron shell of the hermes-agent flake)";

    hermesHome = lib.mkOption {
      type = lib.types.str;
      default = "/home/marc/.hermes";
      description = ''
        CLIENT state of the window (registry, logs, window layout). Must stay
        writable by marc: the shared service home is not, see the header.
      '';
    };

    hermesBinary = lib.mkOption {
      type = lib.types.str;
      default = "/run/current-system/sw/bin/hermes";
      description = ''
        Runtime the shell launches locally. The system binary by default: it
        carries the managed-home fixer, see the header.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [
      (inputs.hermes-agent.packages.${pkgs.stdenv.hostPlatform.system}.desktop.override {
        extraEnv = {
          HERMES_DESKTOP_HERMES = cfg.hermesBinary;
          HERMES_HOME = cfg.hermesHome;
          # wofi is spawned by niri, which does not inherit marc's shell
          # sessionVariables: without this hint Electron picks X11 and only works
          # through xwayland-satellite. Same value as modules/home/niri.
          ELECTRON_OZONE_PLATFORM_HINT = "wayland";
        };
      })
    ];
  };
}
