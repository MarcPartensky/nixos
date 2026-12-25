{
  pkgs,
  lib,
  ...
}: let
  # Everything lives under ~/Library/Application Support/supersonic.
  cfgDir = "Library/Application Support/supersonic";

  # Octo (services/octo), not Navidrome (tower:4533): it proxies the same
  # library, accounts and playlists, and is what answers "similar songs".
  serverUrl = "http://tower:5274";

  # Adds a "Recommendations" button to playlist pages: it asks the server for
  # the song radio of 10 random tracks of the playlist and lists what several of
  # them lead to, minus what the playlist already has. Nothing upstream does
  # this from a playlist, neither Supersonic nor Octo.
  supersonic = pkgs.supersonic.overrideAttrs (old: {
    patches = (old.patches or []) ++ [./playlist-recommendations.patch];
  });
in {
  # Supersonic: Subsonic/OpenSubsonic desktop client (Go + Fyne, audio through
  # libmpv, so gapless and exclusive mode keep working from the .app bundle).
  # It talks to Octo on tower over the tailnet through the MagicDNS name
  # "tower:5274", never through the public Pangolin hostname: the /rest API is
  # outside the SSO gate anyway, and tailscale keeps the traffic inside
  # WireGuard (works from any network the Mac joins).
  home.packages = [supersonic];

  # Theme file: the app only reads it, so a store symlink is fine. `force` because
  # the file was first seeded by hand on this Mac. The palette mirrors the Hermes
  # desktop skin (flat neutral greys, one Lavender accent), see hermes-desktop.toml.
  home.file."${cfgDir}/themes/hermes-desktop.toml" = {
    source = ./hermes-desktop.toml;
    force = true;
  };

  # config.toml is rewritten by the app (and holds no secret: the Navidrome
  # password is in the Keychain, service "supersonic", account = server UUID),
  # so it cannot be a symlink into the store. Seed it once, then only keep two
  # lines right: ThemeFile (the nix-provided theme) and the server address, moved
  # from Navidrome to Octo. The server ID does not change, so neither does the
  # Keychain entry. The app rewrites the file on quit: quit it before a switch
  # that changes either line, or the old value comes back.
  home.activation.supersonicConfig = lib.hm.dag.entryAfter ["writeBoundary"] ''
    cfg="$HOME/${cfgDir}"
    run mkdir -p "$cfg/themes"
    if [ ! -e "$cfg/config.toml" ]; then
      run install -m 600 ${./config.toml} "$cfg/config.toml"
    fi
    if ! ${pkgs.gnugrep}/bin/grep -q '^ThemeFile.*hermes-desktop\.toml' "$cfg/config.toml"; then
      run ${pkgs.gnused}/bin/sed -i -E 's|^ThemeFile *=.*|ThemeFile = "hermes-desktop.toml"|' "$cfg/config.toml"
    fi
    if ${pkgs.gnugrep}/bin/grep -qE "^Hostname *= *['\"]http://tower:4533['\"]" "$cfg/config.toml"; then
      run ${pkgs.gnused}/bin/sed -i -E "s|^Hostname *= *['\"]http://tower:4533['\"]|Hostname = \"${serverUrl}\"|" "$cfg/config.toml"
    fi
  '';

  # The nix build ships the bundle inside the profile; expose it as a normal
  # app so Spotlight, Launchpad and the Dock find it. `force` because a manual
  # symlink to the old profile install exists on this Mac.
  home.file."Applications/Supersonic.app" = {
    source = "${supersonic}/Applications/Supersonic.app";
    force = true;
  };
}
