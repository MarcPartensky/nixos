{
  pkgs,
  lib,
  ...
}: let
  # Everything lives under ~/Library/Application Support/supersonic.
  cfgDir = "Library/Application Support/supersonic";
in {
  # Supersonic: Subsonic/OpenSubsonic desktop client (Go + Fyne, audio through
  # libmpv, so gapless and exclusive mode keep working from the .app bundle).
  # It talks to Navidrome on tower over the tailnet through the MagicDNS name
  # "tower:4533", never through the public Pangolin hostname: the /rest API is
  # outside the SSO gate anyway, and tailscale keeps the traffic inside
  # WireGuard (works from any network the Mac joins).
  home.packages = [pkgs.supersonic];

  # Theme file: the app only reads it, so a store symlink is fine. `force` because
  # the file was first seeded by hand on this Mac. The palette mirrors the Hermes
  # desktop skin (flat neutral greys, one Lavender accent), see hermes-desktop.toml.
  home.file."${cfgDir}/themes/hermes-desktop.toml" = {
    source = ./hermes-desktop.toml;
    force = true;
  };

  # config.toml is rewritten by the app (and holds no secret: the Navidrome
  # password is in the Keychain, service "supersonic", account = server UUID),
  # so it cannot be a symlink into the store. Seed it once, then only keep the
  # ThemeFile line pointing at the nix-provided theme: the app rewrites the rest
  # of the file on quit, so this runs after every switch and stays a no-op once
  # the value is right.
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

  # The nix build ships the bundle inside the profile; expose it as a normal
  # app so Spotlight, Launchpad and the Dock find it. `force` because a manual
  # symlink to the old profile install exists on this Mac.
  home.file."Applications/Supersonic.app" = {
    source = "${pkgs.supersonic}/Applications/Supersonic.app";
    force = true;
  };
}
