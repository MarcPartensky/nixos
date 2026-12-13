# LibreWolf on the Mac.
#
# Port of `modules/home/librewolf` (tower, NixOS) to macOS, with the three
# things that cannot travel as-is:
#
#   1. the application. The tower module installs `pkgs.librewolf`; here the
#      .app comes from upstream and stays where it is, so
#      `package = null` (home-manager then only manages the profile, and no
#      second LibreWolf is built from the store).
#   2. the desktop entries. `xdg.desktopEntries` and the `-P Default` launch
#      lines are XDG-only; on macOS a profile is selected from the menu.
#   3. the policies. On macOS, Firefox-family browsers ignore a
#      `distribution/policies.json` dropped in `~/Library/Application Support`;
#      home-manager writes them to the preferences domain instead, which only
#      happens when `darwinDefaultsId` is set (it is null by default on darwin,
#      and home-manager then silently drops `policies` with a warning).
#
# The add-on list is NOT the 28 entries of tower: it is what is actually
# installed in the profile used on this Mac (measured 2026-12-06, 9 add-ons).
# They come from the same NUR `firefox-addons` set, pinned by the flake input.
#
# Known gap: the whole `extensions/` directory is not replaced by nix (that is
# what `profiles.<name>.extensions.packages` does, and it would delete every
# add-on not declared here). The .xpi are symlinked one by one instead, so
# Moodle Buddy, absent from NUR, survives at the next switch.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.librewolf;

  # Same add-on set as tower (modules/home/librewolf), through the NUR overlay
  # that profiles/macos/configuration.nix adds to the global nixpkgs instance.
  firefoxAddons = pkgs.nur.repos.rycee.firefox-addons;

  addons = with firefoxAddons; [
    darkreader
    ublock-origin
    bitwarden
    videospeed
    sponsorblock
    wappalyzer
    cookies-txt
    video-downloadhelper
    youtube-shorts-block
  ];

  # Profile actually in use: LibreWolf names profile directories with a random
  # prefix, so this one is measured, not derived. `profiles.ini` was rewritten
  # by hand several times before: keep the four directories listed below or the
  # other profiles disappear from the profile menu (their data stays on disk).
  profileDir = "Library/Application Support/LibreWolf/Profiles/ahli2nme.default-default-1";

  # Same path convention as home-manager uses for the profile .xpi.
  xpiIn = addon: "${addon}/share/mozilla/extensions/{ec8030f7-c20a-464f-9b0e-13a3a9e97384}/${addon.addonId}.xpi";
in
{
  options.my.librewolf = {
    enable = lib.mkEnableOption "LibreWolf's profile on macOS (app from upstream, config from nix)";
  };

  config = lib.mkIf cfg.enable {
    programs.librewolf = {
      enable = true;

      # No .app from the store: the upstream build is the one in /Applications.
      package = null;

      # Required on darwin as soon as `policies` is used (none here today, but
      # the id is the one read from the bundle: org.mozilla.librewolf).
      darwinDefaultsId = "org.mozilla.librewolf";

      profiles = {
        default = {
          id = 0;
          name = "default-default-1";
          path = "ahli2nme.default-default-1";
          isDefault = true;

          settings = {
            # Self-hosted Firefox Sync storage (services/syncserver on tower).
            # Authentication stays a Mozilla account. Carried over from the
            # hand-written user.js this file replaces.
            "identity.fxaccounts.enabled" = true;
            "identity.sync.tokenserver.uri" = "https://sync.marcpartensky.com/1.0/sync/1.5";

            # LibreWolf ships webgl.disabled=true, which blanks TREK's MapLibre
            # map (maps.marcpartensky.com). Same line as the hand-written one.
            "webgl.disabled" = false;

            # Short tailnet names (https://capi, https://music, ...) are served
            # by tower's internal TLS proxy (services/traefik-intra) with a leaf
            # signed by the private CA of modules/nixos/intra-ca. That root is
            # in the macOS System keychain, but a Firefox-family browser does
            # not read the OS store unless this pref is on: without it the page
            # dies on the certificate (SEC_ERROR_UNKNOWN_ISSUER).
            "security.enterprise_roots.enabled" = true;

            # Same three prefs as the tower profiles.
            "extensions.autoDisableScopes" = 0;
            "toolkit.legacyUserProfileCustomizations.stylesheets" = true;
            "svg.context-properties.content.enabled" = true;
          };

          # YouTube Shorts, without waiting for an add-on update: the shelf, the
          # sidebar entry, the "Shorts" chip and every /shorts/ link rendered in
          # a normal list are dropped. Direct URLs (/shorts/<id>) still open;
          # the `youtube-shorts-block` add-on above is what redirects those.
          userContent = ''
            @-moz-document domain("www.youtube.com") {
              ytd-rich-shelf-renderer[is-shorts],
              ytd-reel-shelf-renderer,
              ytd-guide-entry-renderer:has(a[title="Shorts"]),
              ytd-video-renderer:has(a[href^="/shorts/"]),
              ytd-grid-video-renderer:has(a[href^="/shorts/"]) { display: none !important; }
            }
          '';
        };

        # The three other profiles of this Mac: declared with their directory
        # and name only, so that the rewritten profiles.ini keeps them. They are
        # not configured by nix (no settings, no add-ons): their prefs.js stays
        # authoritative. Delete a block to drop the profile from the menu.
        podcasts = {
          id = 1;
          name = "default-default";
          path = "zj0t22ad.default-default";
        };
        spotify = {
          id = 2;
          name = "default-default-2";
          path = "wgtvrivp.default-default-2";
        };
        empty = {
          id = 3;
          name = "default";
          path = "74ysjg1x.default";
        };
      };
    };

    home.file = lib.listToAttrs (
      map (addon: {
        name = "${profileDir}/extensions/${addon.addonId}.xpi";
        value.source = xpiIn addon;
      }) addons
    );
  };
}
