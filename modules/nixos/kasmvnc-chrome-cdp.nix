# KasmVNC Chrome CDP module: launches Chromium with the Chrome DevTools Protocol
# (remote debugging) in the KasmVNC Plasma session, for Playwright MCP.
#
# WHY a separate module and not inline code in the profile: a NixOS module
# must NOT read `config.<its own options>` in its root-level `let`
# (that turns into "infinite recursion"). The correct form is options + `config =
# mkIf cfg.enable { ... }`, like here.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.kasmvnc.chrome-cdp;
  kasmUser = config.services.kasmvnc.user;
  browserPkg = if cfg.browser == "google-chrome" then pkgs.google-chrome else pkgs.chromium;
  browserBin = if cfg.browser == "google-chrome" then "google-chrome-stable" else "chromium";
  # NixOS does NOT know users.users.<u>.xdg.autostart (that is home-manager, and
  # marc's home is not managed by this nixosConfiguration): we write the
  # .desktop via tmpfiles, pointing to a launcher.
  chromeCdpLauncher = pkgs.writeShellScript "chrome-cdp-launch" ''
    exec ${browserPkg}/bin/${browserBin} \
      --remote-debugging-port=${toString cfg.port} \
      --remote-debugging-address=${cfg.bindAddress} \
      --user-data-dir=${cfg.profileDir} \
      ${lib.concatStringsSep " " cfg.extraFlags} \
      about:blank
  '';
  # Launch the browser from KasmVNC's own xstartup (sessionPrelude), NOT from an
  # XDG autostart entry. Measured 05/12/2026: when the desktop is started by the
  # Sablier door instead of at boot, Plasma never runs its autostart phase (no
  # app-*@autostart.service unit is created and nothing listens on the CDP port
  # again), so the browser the agent drives through Playwright was gone after
  # every wake. The prelude runs with the session env (DISPLAY, XAUTHORITY,
  # session bus), which is exactly what an autostart .desktop provided.
  chromeCdpPrelude = ''
    (
      # Wait for X to answer (KasmVNC serves its TLS port as soon as Xvnc is
      # up), then take the lock: one instance only, the profile is single writer.
      n=0
      while [ "$n" -lt 90 ]; do
        ${pkgs.curl}/bin/curl -skf -o /dev/null --max-time 2 https://127.0.0.1:${toString config.services.kasmvnc.port}/ && break
        n=$((n + 1))
        sleep 1
      done
      ${pkgs.curl}/bin/curl -sf -o /dev/null --max-time 2 http://127.0.0.1:${toString cfg.port}/json/version && exit 0
      exec ${chromeCdpLauncher}
    ) &
  '';
in {
  options.services.kasmvnc.chrome-cdp = {
    enable = lib.mkEnableOption "Chrome/Chromium with CDP in the KasmVNC session";
    browser = lib.mkOption {
      type = lib.types.enum [ "chromium" "google-chrome" ];
      default = "chromium";
      description = "Browser to install and launch";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 9222;
      description = "CDP debug port";
    };
    bindAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "CDP listen address (loopback by default: never on the LAN)";
    };
    profileDir = lib.mkOption {
      type = lib.types.str;
      default = "/home/${kasmUser}/chrome-cdp-profile";
      description = "Persistent Chrome profile directory";
    };
    extraFlags = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Additional Chrome flags";
    };
    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Open the CDP port to the firewall (not advised: CDP = full control)";
    };
    exposePublic = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Expose CDP via Pangolin (SSO required)";
    };
    publicDomain = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "CDP public domain";
    };
  };

  config = lib.mkIf cfg.enable {
    services.kasmvnc.extraPackages = [ browserPkg ];

    systemd.tmpfiles.rules = [
      "d ${cfg.profileDir} 0700 ${kasmUser} users - -"
      # The autostart entry of older versions is gone (see the prelude above):
      # remove the leftover so two instances never race for the profile.
      "r /home/${kasmUser}/.config/autostart/chrome-cdp.desktop"
    ];

    services.kasmvnc.sessionPrelude = [ chromeCdpPrelude ];

    networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall [ cfg.port ];
  };
}
