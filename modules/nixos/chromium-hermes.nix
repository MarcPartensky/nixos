# System half of the agent browser.
#
# Two things live here:
#   * the mandatory policies of modules/home/chromium-hermes/policies.nix,
#     i.e. marc's Zen prefs ported to Chromium. Chromium reads mandatory
#     policies from the system only; a user-level policies/managed directory
#     is ignored (measured on ungoogled-chromium 154). On Linux that means
#     /etc/chromium/policies/managed, which every Chromium on the host picks
#     up -- including tower's Kasm browser, hence opt-in per host.
#   * the browser itself (packages, theme, login service). On the Linux hosts
#     marc's home profile is a *standalone* home-manager configuration, so
#     `nixos-rebuild switch` never activates it: installing the browser
#     system-wide is what makes it deployable at all. The derivations come
#     from modules/home/chromium-hermes/core.nix, shared with the macOS
#     (home-manager) side, so there is still one configuration.
{ config, lib, pkgs, ... }:
let
  cfg = config.my.chromiumHermesPolicies;
  browserCfg = cfg.browser;

  # Chromium derives the ID of an unpacked extension from its path, so the
  # theme needs a stable path: systemd-tmpfiles symlinks it into the user's
  # home once, out of the way of the store path that changes every rebuild.
  themeDir = "${cfg.homeDirectory}/.local/share/chromium-hermes/theme";

  core = import ../home/chromium-hermes/core.nix {
    inherit pkgs lib themeDir;
    port = browserCfg.port;
    extensions = browserCfg.extensions;
    extraFlags = browserCfg.extraFlags;
    # The profile follows whoever runs it: marc's session gets marc's, and a
    # Hermes test run gets its own instead of fighting over the same one.
    profileDir = "$HOME/.chromium-hermes-agent";
  };

  # `systemd.user.services` is installed for *every* user, and this unit only
  # makes sense for marc's graphical session: the others get a no-op.
  guardedLauncher = pkgs.writeShellScript "chromium-hermes-user" ''
    if [ "$(id -un)" != "${browserCfg.user}" ]; then
      echo "chromium-hermes: skipping, this unit is for ${browserCfg.user}"
      exit 0
    fi
    if [ -z "''${DISPLAY:-}" ] && [ -z "''${WAYLAND_DISPLAY:-}" ]; then
      # No graphical session to talk to (e.g. the Deck in Game Mode, where
      # the user manager has no DISPLAY): Chromium dies at ozone init after
      # writing a fresh 4 MiB BrowserMetrics file, and Restart=on-failure
      # turned that into a new metrics file every 5 s until the disk filled
      # (2026-12-15, 179 GB). Exiting 0 makes systemd leave the unit alone
      # until a desktop session (Plasma on the Deck) provides a display.
      echo "chromium-hermes: skipping, no DISPLAY or WAYLAND_DISPLAY in this session"
      exit 0
    fi
    exec ${core.launcher}/bin/chromium-hermes
  '';
in {
  options.my.chromiumHermesPolicies = {
    enable = lib.mkEnableOption "the agent browser's mandatory Chromium policies";

    homeDirectory = lib.mkOption {
      type = lib.types.str;
      default = "/home/marc";
      description = "Home directory the download policy points at.";
    };

    browser = {
      enable = lib.mkEnableOption "the agent browser itself (packages, theme, login service)";

      user = lib.mkOption {
        type = lib.types.str;
        default = "marc";
        description = "User whose session the browser belongs to.";
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 9222;
        description = "CDP port, bound to 127.0.0.1 only.";
      };

      extensions = lib.mkOption {
        type = lib.types.listOf (import ../home/chromium-hermes/extension-type.nix { inherit lib; });
        default = import ../home/chromium-hermes/extensions.nix;
        description = "Chrome Web Store extensions to load (shared with the macOS side).";
      };

      extraFlags = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Extra Chromium flags, appended after the defaults.";
      };

      autoStart = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Start the browser in the user's graphical session.";
      };
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      environment.etc."chromium/policies/managed/hermes.json".text =
        (import ../home/chromium-hermes/policies.nix {
          inherit lib;
          inherit (cfg) homeDirectory;
        }).json;
    }

    (lib.mkIf browserCfg.enable {
      # The launcher pulls the browser, the theme and the extensions in.
      environment.systemPackages = [ core.launcher core.ensure core.seeder ];

      systemd.tmpfiles.rules = [
        "d ${cfg.homeDirectory}/.local/share/chromium-hermes 0755 ${browserCfg.user} users -"
        "L+ ${themeDir} - - - - ${core.themeStoreDir}"
      ];

      # NixOS user units are *not* written in the section style home-manager
      # uses: no `Unit`/`Service`/`Install`, but unitConfig/serviceConfig.
      systemd.user.services."chromium-hermes" = lib.mkIf browserCfg.autoStart {
        description = "Ungoogled-Chromium agent browser (CDP)";
        wantedBy = [ "graphical-session.target" "default.target" ];
        unitConfig.PartOf = [ "graphical-session.target" ];
        serviceConfig = {
          ExecStart = "${guardedLauncher}";
          # on-failure, not always: the no-op for the other users exits 0.
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
    })
  ]);
}
