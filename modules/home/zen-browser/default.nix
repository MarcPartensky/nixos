{
  inputs,
  pkgs,
  lib,
  ...
}: let
  firefoxAddons = pkgs.nur.repos.rycee.firefox-addons;

  extensionList = with firefoxAddons; [
    darkreader
    ublock-origin
    bitwarden
    # tabliss
    sidebery
    # umatrix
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
    # youtube-high-definition
    # enhancer-for-youtube
    # proton-pass
  ];

  makeExtensionPolicy = addon: {
    name = addon.addonId;
    value = {
      installation_mode = "force_installed";
      install_url = "file://${addon}/share/mozilla/extensions/{ec8030f7-c20a-464f-9b0e-13a3a9e97384}/${addon.addonId}.xpi";
    };
  };

  prefs = {
    # Dark theme
    "ui.systemUsesDarkTheme" = 1;
    "browser.theme.content-theme" = 0;
    "browser.theme.toolbar-theme" = 0;
    "layout.css.prefers-color-scheme.content-override" = 0;
    "extensions.activeThemeID" = "firefox-compact-dark@mozilla.org";

    # Download configuration
    "browser.download.dir" = "/home/marc/downloads";
    "browser.download.folderList" = 2;
    "browser.download.useDownloadDir" = true;
    "browser.download.manager.showWhenStarting" = false;
    "browser.helperApps.alwaysAsk.force" = false;

    # Privacy (LibreWolf/Arkenfox hardening)
    # No need to log back in after a reboot
    "network.cookie.cookieBehavior" = 1;
    "privacy.clearOnShutdown.cookies" = false;
    "privacy.clearOnShutdown.history" = false;
    "privacy.sanitize.sanitizeOnShutdown" = false;
    "privacy.resistFingerprinting" = false;

    # The rest we protect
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

    # Self-hosted Firefox Sync storage (services/syncserver on tower, k3s pod
    # behind the sync Sablier door). Same pair as the LibreWolf profiles.
    # Locked like every pref in this set: the tokenserver URI is not meant to
    # drift back to Mozilla's.
    "identity.fxaccounts.enabled" = true;
    "identity.sync.tokenserver.uri" = "https://sync.marcpartensky.com/1.0/sync/1.5";

    # Zen window sync: OFF on purpose.
    # Window Sync mirrors every tab into every open window, so a second window
    # is not a second window: it is a full clone of the first (same tab list,
    # same titles). Both clones are then saved in sessionstore.jsonlz4 and both
    # are restored on every launch, so the duplicate window never goes away by
    # itself. Upstream bug zen-browser/desktop#14229 ("Window Sync causes
    # persistent duplicate windows (mirrored tabs) on session restore"), still
    # present in 1.22.3b. With sync off, Ctrl+N gives a normal independent
    # window, which is what a tiling WM user wants.
    "zen.window-sync.enabled" = false;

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

  # THE MAGIC FUNCTION
  mkPWA = {
    name,
    url,
    icon ? "web-browser",
  }:
    pkgs.makeDesktopItem {
      name = "pwa-${name}";
      desktopName = name;
      exec = "${pkgs.firefoxpwa}/bin/firefoxpwa profile launch --name ${name} --url ${url}";
      icon = icon;
      categories = ["Network" "WebBrowser"];
      terminal = false;
      type = "Application";
    };
in {
  nixpkgs.overlays = [inputs.nur.overlays.default];

  home.packages = [
    (mkPWA {
      name = "YouTube PWA";
      url = "https://youtube.com";
      icon = "youtube";
    })
    pkgs.firefoxpwa
    (
      pkgs.wrapFirefox
      inputs.zen-browser.packages.${pkgs.stdenv.hostPlatform.system}.zen-browser-unwrapped
      {
        nativeMessagingHosts = [
          pkgs.firefoxpwa
          pkgs.pywalfox-native
        ];
        extraPolicies = {
          PasswordManagerEnabled = false;
          OfferToSaveLogins = false;
          DisableTelemetry = true;
          DisableFirefoxAccounts = false;

          # The tailnet internal CA. Firefox/Zen on Linux NEVER reads the OS
          # trust store: Certificates.ImportEnterpriseRoots (and the
          # security.enterprise_roots.enabled pref it drives) exists on Windows
          # and macOS only, Mozilla WONTFIX bug 1600509. So the OS bundle built
          # by modules/nixos/intra-ca-trust.nix (/etc/ssl/certs/ca-certificates.crt
          # = Mozilla roots + Marc Intra Root CA) is invisible to Zen, and the
          # short internal names that CA signs (https://capi, https://vault, ...)
          # die on SEC_ERROR_UNKNOWN_ISSUER while curl and the rest of the system
          # accept them. The documented Linux answer is to load the system
          # PKCS#11 trust module: p11-kit-trust.so reads the same OS bundle and
          # exposes every certificate in it as a trusted CA, i.e. exactly the set
          # curl trusts. Certificates.Install is deliberately NOT used: it imports
          # the file into the profile NSS DB with empty trust flags ",," and that
          # untrusted duplicate shadows the module's trusted copy, so NSS keeps
          # reporting SEC_ERROR_UNTRUSTED_ISSUER. The module is referenced through
          # the flake, never a bare store path, so it stays in the closure instead
          # of being garbage-collected under the profile's feet.
          SecurityDevices = {
            "p11-kit-trust" = "${pkgs.p11-kit}/lib/pkcs11/p11-kit-trust.so";
          };

          ExtensionSettings = builtins.listToAttrs (map makeExtensionPolicy extensionList);
          Extensions = {
            Locked = [
              "uBlock0@raymondhill.net"
              "446900e4-71c2-419f-a6a7-df9c091e268b"
            ];
          };
          SearchEngines = {
            Default = "ddg";
            Add = [
              {
                Name = "nixpkgs packages";
                URLTemplate = "https://search.nixos.org/packages?query={searchTerms}";
                IconURL = "https://wiki.nixos.org/favicon.ico";
                Alias = "@np";
              }
            ];
          };
        };

        extraPrefs = lib.concatLines (
          lib.mapAttrsToList (
            name: value: ''lockPref(${lib.strings.toJSON name}, ${lib.strings.toJSON value});''
          )
          prefs
        );
      }
    )
  ];
}
