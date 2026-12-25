{
  lib,
  config,
  pkgs,
  ...
}: let
  cfg = config.my.feishin;

  # The desktop app keeps its settings in Electron's localStorage, out of reach
  # of Nix: the FS_* variables only exist in the web image
  # (services/quadlets/containers.nix). The patch makes it read the
  # FEISHIN_SETTINGS JSON and apply it over the stored settings.
  patched = pkgs.feishin.overrideAttrs (old: {
    patches = (old.patches or []) ++ [./declarative-settings.patch];
  });

  # Separate wrapper: changing a setting does not rebuild the Electron app.
  package = pkgs.symlinkJoin {
    name = "feishin-configured-${patched.version}";
    paths = [patched];
    nativeBuildInputs = [pkgs.makeWrapper];
    postBuild = ''
      wrapProgram $out/bin/feishin \
        --set FEISHIN_SETTINGS ${lib.escapeShellArg (builtins.toJSON cfg.settings)} \
        --set ANALYTICS_DISABLED true \
        --set SERVER_NAME ${lib.escapeShellArg cfg.server.name} \
        --set SERVER_TYPE ${lib.escapeShellArg cfg.server.type} \
        --set SERVER_URL ${lib.escapeShellArg cfg.server.url}
    '';
  };

  # Settings the main process reads from config.json before the window exists.
  # Same values as above, otherwise the app asks for a restart on first launch.
  mainSettings = pkgs.writeText "feishin-main.json" (builtins.toJSON {
    disable_auto_updates = cfg.settings.window.disableAutoUpdate;
    playbackType = cfg.settings.playback.type;
    window_window_bar_style = cfg.settings.window.windowBarStyle;
  });
in {
  options.my.feishin = {
    enable = lib.mkEnableOption "Feishin (Subsonic desktop client) with declarative settings";

    server = {
      name = lib.mkOption {
        type = lib.types.str;
        default = "Octo";
        description = "Server name, prefilled in the login form.";
      };
      type = lib.mkOption {
        type = lib.types.enum ["jellyfin" "navidrome" "subsonic"];
        # Not "navidrome": its JWT expires after 48h, the Subsonic token does not.
        default = "subsonic";
        description = "Server type, prefilled in the login form.";
      };
      url = lib.mkOption {
        type = lib.types.str;
        # Octo (services/octo), not Navidrome's own 4533: same library, plus
        # the blended radio and the generated playlists.
        default = "http://tower:5274";
        description = "Server URL, prefilled in the login form.";
      };
    };

    settings = lib.mkOption {
      type = (pkgs.formats.json {}).type;
      description = ''
        Feishin settings, shaped like its settings store
        (src/renderer/store/settings.store.ts upstream). They win on every
        launch: a value set here and changed in the UI comes back at restart.
        Anything not listed stays editable in the UI.
      '';
    };
  };

  config = lib.mkMerge [
    {
      my.feishin.settings = lib.mapAttrsRecursive (_: lib.mkDefault) {
        general = {
          # Same look as the web client: Catppuccin Mocha, lavender accent.
          theme = "catppuccinMocha";
          themeDark = "catppuccinMocha";
          accent = "rgb(180, 190, 254)";
          useThemeAccentColor = false;
          # Feishin derives ten shades from the accent. 2 is the lavender itself;
          # the default 6 is a saturated blue.
          useThemePrimaryShade = false;
          primaryShade = 2;
          followSystemTheme = false;
          language = "fr";
        };
        playback = {
          # mpv (shipped in the package's PATH): gapless, plays every format.
          type = "local";
          transcode.enabled = false;
        };
        window = {
          # Native frame: niri draws the decorations, no Windows title bar.
          windowBarStyle = "linux";
          disableAutoUpdate = true;
        };
      };
    }

    (lib.mkIf cfg.enable {
      # hiPrio: users/marc/packages.nix, shared with the deck, installs the
      # stock package.
      home.packages = [(lib.hiPrio package)];

      # config.json is rewritten by the app (window bounds, encrypted
      # password), so only our keys are merged into it. A new file needs the
      # migration version, else the app clears it on first launch.
      home.activation.feishinConfig = lib.hm.dag.entryAfter ["writeBoundary"] ''
        feishinDir="${config.xdg.configHome}/feishin"
        run mkdir -p "$feishinDir"
        if [ ! -s "$feishinDir/config.json" ]; then
          run install -m 600 ${pkgs.writeText "feishin-config.json" (builtins.toJSON {
          __internal__.migrations.version = patched.version;
        })} "$feishinDir/config.json"
        fi
        if feishinTmp="$(${pkgs.jq}/bin/jq -s '.[0] * .[1]' "$feishinDir/config.json" ${mainSettings})"; then
          if [ -z "''${DRY_RUN:-}" ]; then
            printf '%s\n' "$feishinTmp" > "$feishinDir/config.json"
          fi
        else
          warnEcho "feishin: config.json is not valid JSON, left untouched"
        fi
      '';
    })
  ];
}
