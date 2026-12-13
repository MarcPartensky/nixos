# Zen Browser on the Mac.
#
# Port of `modules/home/zen-browser` (tower) to macOS. Two structural
# differences, both measured, not cosmetic:
#
#   1. the application. `inputs.zen-browser` (youwen5/zen-browser-flake) only
#      declares `supportedSystems = [ "x86_64-linux" "aarch64-linux" ]`, so
#      there is no darwin package to wrap: Zen.app has to come from upstream
#      (zen-browser.app, .dmg), exactly like the LibreWolf .app. This module
#      therefore owns the profile, never the binary.
#   2. `wrapFirefox` is what made the tower config elegant: policies and
#      `lockPref` were baked into a wrapped browser, hence real locks. On macOS
#      we cannot wrap an app we did not build, so the same preferences land in
#      `user.js` (applied at every start, but user-editable) and the add-ons in
#      `<profile>/extensions/`. That is the limit of declarative without the
#      package, and it is deliberate.
#
# What is copied from tower: the add-on list (28), the theme and privacy prefs.
# What is dropped: firefoxpwa / pywalfox native messaging hosts and the PWA
# desktop entries (Linux-only), and `/home/marc/downloads` (no such path here).
#
# First run: Zen creates `~/Library/Application Support/zen` if absent. If
# Zen ends up using another directory name (uppercase `Zen` on some builds),
# `about:support` > "Profile Directory" gives the truth: fix `appDir` below
# rather than the other way round.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.my.zenBrowser;

  # Same add-on set as tower (modules/home/zen-browser), through the NUR overlay
  # that profiles/macos/configuration.nix adds to the global nixpkgs instance.
  firefoxAddons = pkgs.nur.repos.rycee.firefox-addons;

  # Same set as tower, minus the comments that were already commented out there.
  addons = with firefoxAddons; [
    darkreader
    ublock-origin
    bitwarden
    sidebery
    refined-github
    single-file
    videospeed
    sponsorblock
    return-youtube-dislikes
    privacy-badger
    tab-stash
    youtube-shorts-block
    about-sync
    auto-tab-discard
    catppuccin-mocha-mauve
    clearurls
    container-colors
    don-t-fuck-with-paste
    export-tabs-urls-and-titles
    enhanced-github
    floccus
    linkwarden
    pwas-for-firefox
    pywalfox
    session-sync
    spoof-timezone
    tab-counter-plus
    tab-session-manager
  ];

  profileDir = "${cfg.appDir}/Profiles/${cfg.profilePath}";

  prefs = {
    # Dark theme
    "ui.systemUsesDarkTheme" = 1;
    "browser.theme.content-theme" = 0;
    "browser.theme.toolbar-theme" = 0;
    "layout.css.prefers-color-scheme.content-override" = 0;
    "extensions.activeThemeID" = "firefox-compact-dark@mozilla.org";

    # Downloads: the tower value was /home/marc/downloads
    "browser.download.dir" = "/Users/marc/Downloads";
    "browser.download.folderList" = 2;
    "browser.download.useDownloadDir" = true;
    "browser.download.manager.showWhenStarting" = false;
    "browser.helperApps.alwaysAsk.force" = false;

    # Privacy (LibreWolf/Arkenfox hardening)
    "network.cookie.cookieBehavior" = 1;
    "privacy.clearOnShutdown.cookies" = false;
    "privacy.clearOnShutdown.history" = false;
    "privacy.sanitize.sanitizeOnShutdown" = false;
    "privacy.resistFingerprinting" = false;
    "privacy.trackingprotection.enabled" = true;
    "privacy.trackingprotection.fingerprinting.enabled" = true;
    "privacy.trackingprotection.cryptomining.enabled" = true;
    "network.http.referer.XOriginPolicy" = 2;
    "network.dns.disablePrefetch" = true;
    "network.prefetch-next" = false;
    "dom.event.clipboardevents.enabled" = false;

    # Telemetry and useless services
    "browser.newtabpage.activity-stream.feeds.telemetry" = false;
    "browser.ping-centre.telemetry" = false;
    "extensions.pocket.enabled" = false;
    "toolkit.telemetry.enabled" = false;
    "toolkit.telemetry.unified" = false;

    # Interface and misc
    "extensions.autoDisableScopes" = 0;
    "toolkit.legacyUserProfileCustomizations.stylesheets" = true;
    "browser.startup.homepage" = "https://duckduckgo.com";
    "browser.tabs.unloadOnLowMemory" = true;
    "browser.ctrlTab.sortByRecentlyUsed" = true;

    # No popup
    "browser.translations.enable" = false;
    "signon.rememberSignons" = false;
  };

  userJs = lib.concatLines (
    lib.mapAttrsToList (
      name: value: ''user_pref("${name}", ${builtins.toJSON value});''
    ) prefs
  );
in
{
  options.my.zenBrowser = {
    enable = lib.mkEnableOption "Zen Browser's profile on macOS (app from upstream, config from nix)";

    appDir = lib.mkOption {
      type = lib.types.str;
      default = "Library/Application Support/zen";
      description = ''
        Zen's application directory, relative to $HOME. Verify with
        `about:support` > "Profile Directory" if the profile is ignored.
      '';
    };

    profilePath = lib.mkOption {
      type = lib.types.str;
      default = "marc";
      description = "Profile directory, under `Profiles/`.";
    };
  };

  config = lib.mkIf cfg.enable {
    # `profiles.ini` is created once, as a real file, instead of being a symlink
    # into the store: Firefox rewrites it on startup (it maintains one
    # [Install...] section per installation, and updates Default), and a
    # read-only profiles.ini turns that into a silent write failure. So: nix
    # seeds it, Zen then owns it. Delete the file to get the nix version back.
    home.activation.zenBrowserProfile = lib.hm.dag.entryAfter ["writeBoundary"] ''
      $DRY_RUN_CMD mkdir -p "$HOME/${cfg.appDir}"
      if [[ ! -e "$HOME/${cfg.appDir}/profiles.ini" ]]; then
        $DRY_RUN_CMD cat > "$HOME/${cfg.appDir}/profiles.ini" <<'INI'
      [Profile0]
      Name=marc
      IsRelative=1
      Path=Profiles/${cfg.profilePath}
      Default=1

      [General]
      StartWithLastProfile=1
      Version=2
      INI
      fi
    '';

    home.file =
      {
        "${profileDir}/user.js".text = ''
          // Generated by Home Manager (modules/home-mac/zen-browser).
          ${userJs}
        '';

        # Where the .xpi below live; an empty profile has no extensions/ yet.
        "${profileDir}/.keep".text = "";
      }
      // lib.listToAttrs (
        map (addon: {
          name = "${profileDir}/extensions/${addon.addonId}.xpi";
          value.source = "${addon}/share/mozilla/extensions/{ec8030f7-c20a-464f-9b0e-13a3a9e97384}/${addon.addonId}.xpi";
        }) addons
      );
  };
}
