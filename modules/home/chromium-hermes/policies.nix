# Mandatory Chromium policies of the agent browser: marc's Zen browser prefs
# (see modules/home/zen-browser) translated into Chromium's vocabulary.
#
# Chromium only honours mandatory policies coming from the system -- a
# user-level policies/managed directory is ignored (measured on
# ungoogled-chromium 154: URLBlocklist in
# $XDG_CONFIG_HOME/chromium/policies/managed had no effect). So this file is
# consumed by the system layer twice:
#   - Linux: modules/nixos/chromium-hermes.nix writes it to
#     /etc/chromium/policies/managed/hermes.json
#   - macOS: profiles/macos/configuration.nix writes it as
#     /Library/Managed Preferences/<user>/org.chromium.Chromium.plist
#
# Returns { json, plist, policies }.
{ lib, homeDirectory }:
let
  policies = {
    # --- passwords and autofill (signon.rememberSignons = false) ----------
    PasswordManagerEnabled = false;
    PasswordLeakDetectionEnabled = false;
    AutofillAddressEnabled = false;
    AutofillCreditCardEnabled = false;
    BrowserSignin = 0;
    SyncDisabled = true;

    # --- telemetry, field trials, translations ---------------------------
    MetricsReportingEnabled = false;
    UrlKeyedAnonymizedDataCollectionEnabled = false;
    ChromeVariations = 0;
    UserFeedbackAllowed = false;
    TranslateEnabled = false;
    SearchSuggestEnabled = false;

    # --- network: no prefetch, no DoH (AdGuard Home does the filtering) ---
    NetworkPredictionOptions = 2;
    DnsOverHttpsMode = "off";
    BlockThirdPartyCookies = true;
    PrivacySandboxAdTopicsEnabled = false;
    PrivacySandboxSiteEnabledAdsEnabled = false;
    PrivacySandboxAdMeasurementEnabled = false;
    DefaultNotificationsSetting = 2;
    EnableMediaRouter = false;

    # --- downloads (browser.download.dir + useDownloadDir) ---------------
    DownloadDirectory = "${homeDirectory}/downloads";
    PromptForDownloadLocation = false;

    # --- search: DuckDuckGo by default, @np/@no site search ---------------
    DefaultSearchProviderEnabled = true;
    DefaultSearchProviderName = "DuckDuckGo";
    DefaultSearchProviderKeyword = "ddg";
    DefaultSearchProviderSearchURL = "https://duckduckgo.com/?q={searchTerms}";
    DefaultSearchProviderIconURL = "https://duckduckgo.com/favicon.ico";
    DefaultSearchProviderSuggestURL = "";
    SiteSearchSettings = [
      {
        name = "nixpkgs packages";
        shortcut = "np";
        url = "https://search.nixos.org/packages?query={searchTerms}";
      }
      {
        name = "nixos options";
        shortcut = "no";
        url = "https://search.nixos.org/options?query={searchTerms}";
      }
    ];

    # --- memory (browser.tabs.unloadOnLowMemory, auto-tab-discard) -------
    HighEfficiencyModeEnabled = true;

    # --- home page (browser.startup.homepage) ----------------------------
    HomepageLocation = "https://duckduckgo.com/";
    HomepageIsNewTabPage = false;
    NewTabPageLocation = "https://duckduckgo.com/";
  };

  # Nix -> Apple plist, for the keys used above (bool, int, string, list,
  # dict). The list is an array of dicts for SiteSearchSettings.
  toPlist = value:
    if lib.isBool value then (if value then "<true/>" else "<false/>")
    else if lib.isInt value then "<integer>${toString value}</integer>"
    else if lib.isString value then "<string>${value}</string>"
    else if lib.isList value then "<array>${lib.concatMapStrings toPlist value}</array>"
    else if lib.isAttrs value then
      "<dict>${
        lib.concatStrings (lib.mapAttrsToList (key: item: "<key>${key}</key>${toPlist item}") value)
      }</dict>"
    else throw "unsupported plist value: ${builtins.toJSON value}";
in {
  inherit policies;
  json = builtins.toJSON policies;
  plist = ''
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    ${toPlist policies}
    </plist>
  '';
}
