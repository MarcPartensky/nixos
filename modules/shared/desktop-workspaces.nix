# One workspace stack, two window managers.
#
# niri (Linux, modules/home/niri) and OmniWM (macOS, modules/home-mac/omniwm)
# are configured by two different languages (KDL window-rules vs Luau rules),
# but the policy they encode is the same: which app belongs on which row of the
# grid. Keeping that table in one file is what stops the two desktops from
# drifting apart — adding an app is one row here, not two edits in two formats.
#
# This file is a plain list, imported by both modules; it is NOT a module.
#
# Per row:
#   workspace     row number, as a string, in both WMs
#   note          why the row exists (comment only)
#   maximized     open the app full width of its row
#                 niri: open-maximized / OmniWM: initialContainerPrimarySpan 1.0
#   niriAppIds    regexes matched against the Wayland app_id (niri `app-id`)
#   macBundleIds  bundle identifiers, matched literally by OmniWM
#
# Both matchers are alternations because Electron apps take their app_id from
# StartupWMClass while GTK apps use the desktop file id.
[
  {
    workspace = "1";
    note = "terminals";
    maximized = true;
    niriAppIds = ["Alacritty"];
    macBundleIds = ["org.alacritty"];
  }
  {
    workspace = "2";
    note = "the browser marc reads in (niri: zen)";
    niriAppIds = ["^zen"];
    macBundleIds = [
      "app.zen-browser.zen"
      "org.mozilla.librewolf"
      "org.mozilla.firefox"
    ];
  }
  {
    workspace = "3";
    note = "music and the agent harnesses";
    niriAppIds = [
      "Spotify"
      # Supersonic, the Navidrome/Octo client (Go + Fyne): no StartupWMClass
      # in its .desktop, so the app_id is the binary name. Same row as its
      # macOS bundle id below.
      "Supersonic"
      "(?i)^feishin$"
      # Hermes Desktop: Electron sets its app_id to the StartupWMClass of the
      # XDG entry, com.nousresearch.hermes.
      "(?i)^(com\\.nousresearch\\.)?hermes"
      # thClaws shell: Gtk.Application app_id == desktop file id.
      "(?i)^(com\\.marcpartensky\\.)?thclaws"
    ];
    macBundleIds = [
      "org.nixos.Supersonic"
      "com.nousresearch.hermes"
      "com.marcpartensky.thclaws"
    ];
  }
  {
    workspace = "4";
    note = "the browser Hermes drives over CDP, plus the messaging apps";
    niriAppIds = [
      "^chromium-browser"
      "(?i)^(com\\.hnc\\.)?discord(app)?$"
      "(?i)^(signal|signal-desktop|org\\.whispersystems\\.signal-desktop)$"
      "(?i)^(element|element-desktop|im\\.riot\\.element|io\\.element\\.element)$"
      "(?i)^(com\\.automattic\\.beeper\\.desktop|beeper)$"
      "(?i)^(com\\.microsoft\\.teams2|teams-for-linux)$"
    ];
    macBundleIds = [
      "io.ungoogled-software.ungoogled-chromium"
      "com.hnc.Discord"
      "org.whispersystems.signal-desktop"
      "im.riot.app"
      "rs.robius.robrix"
      "com.automattic.beeper.desktop"
      "com.microsoft.teams2"
    ];
  }
  {
    workspace = "6";
    note = "mail, on a quiet row of its own";
    niriAppIds = [
      "(?i)^(org\\.mozilla\\.)?thunderbird$"
      "(?i)^(github\\.com)?vladimiry.*electron.?mail$"
    ];
    macBundleIds = [
      "org.mozilla.thunderbird"
      "github.comvladimiryElectronMail"
    ];
  }
]
