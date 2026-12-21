{
  lib,
  config,
  pkgs,
  ...
}: let
  cfg = config.my.supersonic;
  # Linux config dir (Fyne/XDG), unlike the macOS build which lives under
  # ~/Library/Application Support/supersonic (modules/home-mac/supersonic).
  cfgDir = ".config/supersonic";
in {
  options.my.supersonic = {
    enable = lib.mkEnableOption "Supersonic (Subsonic desktop client)";
  };

  config = lib.mkIf cfg.enable {
    # Supersonic: Subsonic/OpenSubsonic desktop client (Go + Fyne, audio
    # through libmpv). Linux counterpart of the macOS install
    # (modules/home-mac/supersonic): same client, same Hermes desktop theme.
    home.packages = [pkgs.supersonic];

    # Theme file: the app only reads it, so a store symlink is fine. The
    # palette mirrors the Hermes desktop skin (flat neutral greys, one
    # Catppuccin Lavender accent), see hermes-desktop.toml.
    home.file."${cfgDir}/themes/hermes-desktop.toml" = {
      source = ./hermes-desktop.toml;
      force = true;
    };

    # config.toml is rewritten by the app, so it cannot be a symlink into
    # the store. Seed it once (server + username, no secret: the Navidrome
    # password lives in the gnome-keyring secret service, service
    # "supersonic", account = server UUID, stored by the app itself when
    # EnablePasswordStorage is on), then only keep the ThemeFile line
    # pointing at the nix-provided theme. The app re-serialises the file
    # with single quotes (ThemeFile = 'hermes-desktop.toml'), so the guard
    # matches the value, not the quoting.
    home.activation.supersonicConfig = lib.hm.dag.entryAfter ["writeBoundary"] ''
      cfg="$HOME/${cfgDir}"
      run mkdir -p "$cfg/themes"
      if [ ! -e "$cfg/config.toml" ]; then
        run install -m 600 ${./config.toml} "$cfg/config.toml"
      fi
      if ! ${pkgs.gnugrep}/bin/grep -q '^ThemeFile.*hermes-desktop\.toml' "$cfg/config.toml"; then
        run ${pkgs.gnused}/bin/sed -i -E 's|^ThemeFile *=.*|ThemeFile = "hermes-desktop.toml"|' "$cfg/config.toml"
      fi
    '';
  };
}
