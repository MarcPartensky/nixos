# modules/nixos/element-desktop/default.nix
# Element Desktop on tower: the Matrix client of the tailnet, in the palette of
# Hermes Desktop on tower, i.e. the `claude-code` Hermes skin this repo declares
# (services/hermes/skins/claude-code.yaml): neutral greys, no purple, one
# Catppuccin Lavender accent (#b4befe). See ./hermes-desktop.css for the tokens,
# and why a CSS override rather than `custom_themes` (a DEVICE-level setting Nix
# cannot preselect).
#
# The homeserver is the tailnet entry added to modules/intra-hosts.nix:
# `https://matrix`, so the client talks to Synapse directly and never crosses
# the public edge.
#
# The wrapper must make its OWN copy of app.asar, a real file rather than the
# symlink farm below, and must launch THAT copy: Element resolves the webapp
# relative to the asar entry point, and Electron resolves symlinks before
# handing that path over, so a symlinked asar pointed back at the stock
# webapp and the palette never loaded (verified on the laptop, 22/12/2026).
# The stock launcher hardcodes the stock path, so the wrapper rewrites it;
# a copied launcher that still names the stock asar is the same bug one
# level up (also verified on the laptop, 22/12/2026).
{ pkgs, lib, ... }:
let
  # Element Web package as shipped by nixpkgs: a plain directory (64 MB), not an
  # asar, which is what element-desktop's `getAsarPath()` falls back to, in
  # order: ../webapp.asar, ../../webapp.asar, ../webapp (the symlink below).
  elementWeb = pkgs.element-web;

  # Packaged config. Element Desktop reads `$XDG_CONFIG_HOME/Element/config.json`
  # (apps/desktop/README.md, "User-specified config.json") on top of the packaged
  # one, so this stays a default marc can override by hand.
  configJson = pkgs.writeText "element-config.json" (builtins.toJSON {
    default_server_config = {
      "m.homeserver".base_url = "https://matrix";
    };
    brand = "Element";
    branding = {
      # Flat dark login screen with a lavender glow (stock is a mountain photo).
      welcome_background_url = "hermes-welcome.svg";
      # Stock header/logo assets, unchanged.
      auth_header_logo_url = "themes/element/img/logos/element-logo.svg";
      logo_url = "themes/element/img/logos/element-logo.svg";
    };
    # Dark by default. `use_system_theme` is a DEVICE-only setting, out of reach
    # of config.json, but the CSS override repaints light and dark alike, so the
    # look holds either way.
    default_theme = "dark";
    disable_guests = true;
    show_labs_settings = true;
    default_country_code = "US";
  });

  # Symlink farm of the webapp: only the theme stylesheets and config.json are
  # real files, so the palette costs a few MB of store instead of a second copy
  # of the app.
  themedWebapp =
    pkgs.runCommandLocal "element-web-${elementWeb.version}-hermes-desktop" { } ''
      mkdir -p $out
      cp -rs ${elementWeb}/. $out/
      # Directories copied from the store are read-only: make our own copy
      # writable so the stylesheets can be replaced.
      chmod -R u+w $out

      # Appended to every theme stylesheet (light, dark, high contrast,
      # custom) AND to bundle.css, where the raw ramps actually live under
      # `.cpd-theme-dark`/`.cpd-theme-light` (see ./hermes-desktop.css):
      # the override wins whatever theme the settings resolve to.
      for f in $out/bundles/*/theme-*.css $out/bundles/*/bundle.css; do
        cat "$f" ${./hermes-desktop.css} > "$f.new"
        mv "$f.new" "$f"
      done

      # Homeserver https://matrix.
      install -m 0644 ${configJson} $out/config.json

      # Login wallpaper (welcome_background_url points at it).
      install -m 0644 ${./welcome-background.svg} $out/hermes-welcome.svg
    '';
in
{
  # Element Desktop is a graphical app of tower's niri session, not a service.
  environment.systemPackages = [
    (pkgs.runCommandLocal "element-desktop-${pkgs.element-desktop.version}-hermes-desktop"
      {
        meta = pkgs.element-desktop.meta // {
          description = "Element Desktop, Hermes Desktop palette (neutral greys, lavender accent)";
        };
      }
      ''
        mkdir -p $out/share $out/bin
        cp -rs ${pkgs.element-desktop}/share/. $out/share/
        cp -rs ${pkgs.element-desktop}/bin/. $out/bin/
        chmod u+w $out/share/element
        # Real copies, not symlinks (see the header): Electron resolves the
        # symlink farm back to the stock package paths before Element looks
        # for ../webapp, so a symlinked asar loads the stock webapp. The
        # launcher is rewritten to name this copy's asar; the stock one
        # hardcodes the stock path. `--replace-fail` breaks the build if a
        # nixpkgs update moves that path instead of silently serving again.
        rm $out/share/element/app.asar $out/share/element/webapp
        cp ${pkgs.element-desktop}/share/element/app.asar $out/share/element/app.asar
        ln -s ${themedWebapp} $out/share/element/webapp
        rm $out/bin/element-desktop
        cp ${pkgs.element-desktop}/bin/element-desktop $out/bin/element-desktop
        chmod u+w $out/bin/element-desktop
        substituteInPlace $out/bin/element-desktop --replace-fail \
          "${pkgs.element-desktop}/share/element/app.asar" \
          "$out/share/element/app.asar"
      '')
  ];

  assertions = [
    {
      # The client is useless outside the tailnet: https://matrix only resolves
      # through AdGuard / /etc/hosts (modules/intra-hosts.nix).
      assertion = (import ../../intra-hosts.nix) ? matrix;
      message = "modules/nixos/element-desktop needs the `matrix` entry of modules/intra-hosts.nix (homeserver https://matrix)";
    }
  ];
}
