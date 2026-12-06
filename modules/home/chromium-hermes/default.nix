# Ungoogled-Chromium "agent" browser: one config for macOS, the laptop and the
# deck, driven over CDP by Hermes -- and by nothing else, the daily browser
# stays Zen.
#
# Why ungoogled-chromium and not Zen: Zen is a Firefox fork, hence Gecko, and
# Firefox removed the Chrome DevTools Protocol in 141. All that is left there
# is Marionette / WebDriver BiDi, and both force navigator.webdriver = true,
# which is the first thing an anti-bot reads. ungoogled-chromium speaks CDP
# natively, and a minimal client (no Runtime.enable, no Page.enable) leaves
# navigator.webdriver = false.
#
# Marc's Zen customisation, ported:
#   prefs  -> mandatory Chromium policies (./policies.nix, written by the
#             system: Chromium ignores a user-level policies/managed dir)
#   addons -> Chrome Web Store CRX unpacked into the store and loaded with
#             --load-extension (still honoured by Chromium, unlike Google
#             Chrome 137+ which dropped the flag)
#   theme  -> Catppuccin Mocha + Lavender theme extension generated here
#   PWA    -> desktop entries calling --app= (the firefoxpwa equivalent)
#
# This is the *home* consumer of ./core.nix, used where home-manager is wired
# into the system (macOS: nix-darwin). On the Linux hosts marc's home profile
# is a standalone home-manager configuration, out of reach of
# `nixos-rebuild switch`, so the same core is installed system-wide there by
# modules/nixos/chromium-hermes.nix.
#
# Driving it from another machine (the tunnel used by marc-mac-operations):
#   ssh -N -L 19222:127.0.0.1:9222 <host>     # then CDP on 127.0.0.1:19222
#   ssh <host> chromium-hermes-ensure         # start it if it is not up
{ config, lib, pkgs, ... }:
let
  cfg = config.my.chromiumHermes;

  # A stable path in the home, not the store: Chromium derives the ID of an
  # unpacked extension from its path, and a store path changes at every
  # rebuild, so the active theme would be re-applied with a new ID each time.
  themeDir = "${config.home.homeDirectory}/.local/share/chromium-hermes/theme";

  core = import ./core.nix {
    inherit pkgs lib themeDir;
    inherit (cfg) port profileDir extensions extraFlags;
  };
in {
  options.my.chromiumHermes = {
    enable = lib.mkEnableOption "the ungoogled-chromium agent browser (CDP)";

    package = lib.mkOption {
      type = lib.types.package;
      default = (import ./browser.nix { inherit pkgs lib; }).package;
      defaultText = lib.literalExpression "pkgs.ungoogled-chromium";
      description = "Chromium build to run.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 9222;
      description = "CDP port, bound to 127.0.0.1 only.";
    };

    profileDir = lib.mkOption {
      type = lib.types.str;
      default = "${config.home.homeDirectory}/.chromium-hermes-agent";
      defaultText = lib.literalExpression ''"''${config.home.homeDirectory}/.chromium-hermes-agent"'';
      description = "Dedicated profile: never marc's daily browser profile.";
    };

    homeDirectory = lib.mkOption {
      type = lib.types.str;
      default = config.home.homeDirectory;
      description = "Home directory the download policy points at.";
    };

    extensions = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule {
        options = {
          name = lib.mkOption { type = lib.types.str; };
          id = lib.mkOption { type = lib.types.str; };
          version = lib.mkOption { type = lib.types.str; };
          url = lib.mkOption { type = lib.types.str; };
          hash = lib.mkOption { type = lib.types.str; };
        };
      });
      default = import ./extensions.nix;
      description = ''
        Chrome Web Store extensions to load, the Chrome side of marc's Zen
        addons. Adding one needs its ID, its versioned Web Store blob URL and
        the hash of that blob.
      '';
    };

    extraFlags = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Extra Chromium flags, appended after the defaults.";
    };

    pwas = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule {
        options = {
          name = lib.mkOption { type = lib.types.str; };
          url = lib.mkOption { type = lib.types.str; };
          icon = lib.mkOption { type = lib.types.str; default = "chromium"; };
        };
      });
      default = [ { name = "YouTube"; url = "https://www.youtube.com/"; icon = "youtube"; } ];
      description = "Web apps installed as desktop entries (Linux only).";
    };

    autoStart = lib.mkOption {
      type = lib.types.bool;
      default = pkgs.stdenv.isDarwin;
      description = ''
        Keep the browser running at login. Hermes can start it on demand
        anywhere with `chromium-hermes-ensure`.
      '';
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      home.packages = [ cfg.package core.launcher core.ensure ];

      home.file.".local/share/chromium-hermes/theme/manifest.json".text = core.themeManifest;

      home.sessionVariables.CHROMIUM_HERMES_PORT = toString cfg.port;
    }

    (lib.mkIf pkgs.stdenv.isLinux {
      xdg.desktopEntries = {
        chromium-hermes = {
          name = "Chromium (agent)";
          comment = "Ungoogled-Chromium driven by Hermes over CDP (port ${toString cfg.port})";
          exec = "${core.launcher}/bin/chromium-hermes";
          icon = "chromium";
          categories = [ "Network" "WebBrowser" ];
          terminal = false;
        };
      } // lib.listToAttrs (map (pwa: {
        name = "chromium-hermes-${lib.toLower (lib.replaceStrings [ " " "." ] [ "-" "-" ] pwa.name)}";
        value = {
          name = "${pwa.name} (agent)";
          comment = "Web app of the agent browser: ${pwa.url}";
          exec = "${core.launcher}/bin/chromium-hermes --app=${pwa.url}";
          icon = pwa.icon;
          categories = [ "Network" ];
          terminal = false;
        };
      }) cfg.pwas);
    })

    (lib.mkIf (cfg.autoStart && pkgs.stdenv.isLinux) {
      systemd.user.services.chromium-hermes = {
        Unit = {
          Description = "Ungoogled-Chromium agent browser (CDP)";
          PartOf = [ "graphical-session.target" ];
        };
        Service = {
          ExecStart = "${core.launcher}/bin/chromium-hermes";
          Restart = "always";
          RestartSec = 5;
        };
        Install.WantedBy = [ "graphical-session.target" ];
      };
    })

    (lib.mkIf (cfg.autoStart && pkgs.stdenv.isDarwin) {
      # home-manager's own launchd module: `launchd.agents`, not
      # `launchd.user.agents` (that one is nix-darwin's). Each agent is
      # filtered on its `enable` flag, which defaults to false: forget it and
      # the plist is silently never installed.
      launchd.agents.chromium-hermes = {
        enable = true;
        config = {
          # Watchdog rather than a supervised process: a browser frozen on a
          # modal alert keeps its process alive, so "restart when it exits"
          # (KeepAlive) would never fire. The ensure script checks the CDP
          # port *and* the startup log instead, and StartInterval re-runs it
          # every five minutes (also bringing the browser back if marc quits
          # it by hand).
          ProgramArguments = [ "${core.ensure}/bin/chromium-hermes-ensure" ];
          RunAtLoad = true;
          StartInterval = 300;
          StandardOutPath = "/tmp/chromium-hermes.log";
          StandardErrorPath = "/tmp/chromium-hermes.err";
        };
      };
    })
  ]);
}
