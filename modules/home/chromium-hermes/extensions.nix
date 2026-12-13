# Chrome Web Store extensions loaded by the agent browser: the Chrome side of
# marc's Zen addons. Shared by both consumers (the home module on macOS, the
# system module on Linux) and by tower's Kasm Chromium, so the list lives in
# one place.
#
# Each entry pins the Web Store's versioned blob URL, not the update endpoint:
# the update endpoint (clients2.google.com/service/update2/crx?x=id%3D...)
# answers with whatever build is being rolled out at the moment, so the same
# rebuild does not fetch the same bytes twice (measured: a hash mismatch on
# single-file between two builds minutes apart). Blob URLs are versioned and
# stable, so a hash stays valid until the entry is bumped on purpose.
# Refresh one entry with:
#   curl -sS -o /dev/null -w '%{redirect_url}' '<update url>'   # versioned blob
#   nix store prefetch-file --json '<blob url>'                 # hash + version
#
# Each entry also declares how far this config goes into the extension:
#
#   probe      one page of the extension, opened in a background tab by
#              chromium-hermes-extseed when no process of the extension is
#              running. `chrome.storage` only exists inside an extension page,
#              so this is the only way to talk to an idle extension. Needed
#              only by an entry that declares `settings`.
#   settings   the preference keys this config OWNS, under `local` or `sync`,
#              spelled exactly as the extension names them. seed.py writes them
#              at browser start and after any rebuild that changes them, reads
#              them back, and `chromium-hermes-extseed check` exits 1 on drift.
#              `chromium-hermes-extseed dump` prints what the browser really
#              holds: that measurement is where these values come from.
#
# Rules for `settings`, learned the hard way:
#   - preferences only, never runtime state an extension maintains itself
#     (install dates, generated user ids, per-tab caches, alarms, version and
#     last-ping counters): seeding those rewinds them at every start.
#   - keys not listed belong to the extension and are never deleted.
#   - a behaviour change is made HERE, not in the extension's UI: a UI change is
#     drift, and the next browser start reverts it.
#   - no credential, ever: Bitwarden stays installed-but-logged-out on purpose
#     (see its entry). The agent logs in from its own Vaultwarden at the moment
#     of use, not from a secret committed to a world-readable Nix store.
#
# Not portable from Zen (Firefox-only API or native host): sidebery,
# container-colors, pwas-for-firefox, pywalfox, session-sync,
# tab-counter-plus, about-sync, and the Catppuccin theme (Chromium gets the
# theme from core.nix instead).
#
# Deliberately left out: don't-fuck-with-paste (Zen has it) blocks the paste
# path, which is also the clipboard path Playwright uses on the CDP profile.
#
# No uBlock Origin Lite and no Privacy Badger: their declarativeNetRequest
# rulesets did not parse on this build ("Internal error while parsing rules"),
# and a failed load raises a modal alert that freezes the whole browser on
# macOS. Ad blocking happens at the DNS level (AdGuard) instead.
[
  # Bitwarden, installed but never logged in: this profile is the agent's, not
  # marc's vault, and the policies disable the built-in password manager
  # (PasswordManagerEnabled = false, BrowserSignin = 0). A master password has
  # no place in a world-readable store, and an unlocked vault inside a
  # CDP-driven browser is readable by anything that can run JS in a tab.
  { name = "bitwarden"; id = "nngceckbapebfimnlniiiahkandclblb"; version = "2026.11.0";
    url = "https://clients2.googleusercontent.com/crx/blobs/AVFY1MMws-_UxIMn-5XoJcHZsZltKCS2xBayACK9w5dQuNK3KWbzIKJzzmTw69doNFVCkIfyJFPoGt-YLbEy9ZC534BDs5KTd4h-z_ZFiFBiuZwaRF0us5AucxbVD-o9QvDRAMZSmuUiUTRRjoaEswPOfjgP873nBRdjRg/NNGCECKBAPEBFIMNLNIIIAHKANDCLBLB_2026_11_0_0.crx";
    hash = "sha256-W7/EQcarOCqGd7EzrqP8P/K67XzP5usbFhcbQpiTc/I=";
    probe = "popup/index.html"; }

  # Dark Reader: the dark mode marc's Zen has, on every site, without per-site
  # work. Only the global switch is owned here; the per-site exceptions
  # (`enabledFor` / `disabledFor`) stay marc's.
  { name = "dark-reader"; id = "eimadpbcbfnmbkopoojfekhnkhdbieeh"; version = "4.9.135";
    url = "https://clients2.googleusercontent.com/crx/blobs/AVFY1MM0PfGje1oP21iKLPlnNjs97oSf5SiBgCPQy4gBky4anfviPmGbnVTF7rzR205ZKM92JoQOgq25UmJakOSf32RaBBmdEIAJNQmWtoPOHFRqo7uML_UEBqTKpiLtA9wAxlKa5VPTh6sw9XoKdCFJFOCcq1HoubWB/EIMADPBCBFNMBKOPOOJFEKHNKHDBIEEH_4_9_135_0.crx";
    hash = "sha256-C3hXrpL9Ouq0KSu3VaoPEI3mtovBLxjQyH/nV83UCp0=";
    probe = "ui/popup/index.html";
    settings = {
      local.enabledByDefault = true;
      sync.enabledByDefault = true;
    }; }

  # SponsorBlock: skips intro / sponsor / self-promo segments of YouTube. The
  # four flags are the category UI defaults; the segment colours (`barTypes`, a
  # whole category map) and the Invidious instance list stay the extension's.
  { name = "sponsorblock"; id = "mnjggcdmjocbbbhaepdhchncahnbgone"; version = "6.1.6";
    url = "https://clients2.googleusercontent.com/crx/blobs/ARGaeZLHJ8Vz80P2nHzI-KobF2v4XXyh2np5fTc6bGW3IZnulAOTeeh9kyxjhuatucqSWqdXEqUvFtdTV5ilHzmdXUuhlChHDl0QWDLm04op8QjHrmJiIgl0cKrKyUAGdO8AxlKa5d-gx1gn-KHpkTy45j5Mjm7TN7QO/MNJGGCDMJOCBBBHAEPDHCHNCAHNBGONE_6_1_6_0.crx";
    hash = "sha256-VYf+K2qZRhAcoN3nxu/nanVcXuW21uY9/EjH9zbNtP8=";
    probe = "options/options.html";
    settings.sync = {
      autoSkipOnMusicVideosUpdate = true;
      categoryPillUpdate = true;
      changeChapterColor = true;
      chapterCategoryAdded = true;
    }; }

  # Video Speed Controller: keyboard speed control on any video. The values are
  # the extension's own defaults, declared so a profile reset cannot silently
  # change the key bindings or the overlay size behind marc's back.
  { name = "video-speed-controller"; id = "nffaoalbilbmmfgbnbgppjihopabppdk"; version = "0.11.2";
    url = "https://clients2.googleusercontent.com/crx/blobs/ARGaeZL0KXnxYtlScikj2mPwN5SrfnrjeSO-NNxy3dD7ItSKbvDPTBTw3cgU2bUwyG2FDXdNUPK8ZcUjZYdaJf2rZ-g0jSWsd3IOTMIztsbrffY-GZZZdDa6ujrCfedhjwwAxlKa5feiE7wWlKCPuPNJeBSn076x9ucy/NFFAOALBILBMMFGBNBGPPJIHOPABPPDK_0_11_2_0.crx";
    hash = "sha256-0APkGm69DsnHXrwnuBDspQO5+7JPCWpnu/QfBpGOZW0=";
    probe = "ui/options/options.html";
    settings.sync = {
      speed = 1;
      rememberSpeed = false;
      startHidden = false;
      audioBoolean = true;
      controllerOpacity = 0.3;
      controllerButtonSize = 14;
    }; }

  # Video DownloadHelper: downloads the videos yt-dlp cannot reach. Nothing
  # owned: its state blob encodes the TOS consent, which is marc's click to
  # give, so a fresh profile shows the prompt again.
  { name = "video-downloadhelper"; id = "lmjnegcaeklhafolokijcfjliaokphfk"; version = "10.7.9.2";
    url = "https://clients2.googleusercontent.com/crx/blobs/ARGaeZLrU_U7DRssqDTX0zNNgz1EGJ7DqVZH6hT0wNg_SOEz7OPHNzYemQXn4aH5kCir7nyV0TyqmPe45G8p1YC94lRbBJU9i0opEpwuFZhvipRjzLI-LyZjifP6zNe9LARaAMZSmuX7qVlYVWjnWyL-7F07m4r86jZcew/LMJNEGCAEKLHAFOLOKIJCFJLIAOKPHFK_10_7_9_2.crx";
    hash = "sha256-YzZ1q06vxGpkXQVAWOzpM22grfMWYbsl34MtBKn/DpI="; }

  # Wappalyzer: which stack a site runs on. No account, no preference: it keeps
  # counters (`version`, `lastPing`), which are runtime state and not ours.
  { name = "wappalyzer"; id = "gppongmhjkpfnbhagpmjfkannfbllamg"; version = "6.12.9";
    url = "https://clients2.googleusercontent.com/crx/blobs/AVFY1MNJ1Izhml9zQlYs7buvVdcXnns1UjepZ86okiSjMRbODF4jMoQ-OhmLFhGErciO31JFDdZY__In_77voC-2sghtx7UMzgSsLow3QA4RDNZ-fyCLfD0hKYi5DPJ8d5i-AMZSmuXSt1U4pj_r9D0FNhs9hnTrqkgkxw/GPPONGMHJKPFNBHAGPMJFKANNFBLLAMG_6_12_9_0.crx";
    hash = "sha256-IHX8wO0JyonUF6+1L71xOEhqmat/ZEx7EGibNjTLgOc="; }

  # Get cookies.txt LOCALLY: exports the cookies of a tab, which is how a
  # curl / yt-dlp session is handed over. Stateless.
  { name = "get-cookies-txt"; id = "cclelndahbckbenkjhflpdbgdldlbecc"; version = "0.7.2";
    url = "https://clients2.googleusercontent.com/crx/blobs/AVFY1MMQy4EKKVVYo55wvtCFFAaBiNyJ05bX6LG09nHXX9NCqBch6oR0Yc-LgR97sRdw1dCGnlRrqVPu65_Zwybje9_-OuccFdOrQ1MiU49ov_2tPiv3A4YAzRenSD73AKQAxlKa5StPl7PXMBUteSJdMU_OHymHul_e/CCLELNDAHBCKBENKJHFLPDBGDLDLBECC_0_7_2_0.crx";
    hash = "sha256-K7DpVES1k6UwQaOHhSgBF5ce9EBNHRgg2RH3ZXk5y3Y="; }

  # Moodle Buddy: bulk download of CNAM course files. Its settings are a single
  # `options` object kept at the extension defaults, so nothing is owned here:
  # declaring a subset would drop every key not listed.
  { name = "moodle-buddy"; id = "nomahjpllnbcpbggnpiehiecfbjmcaeo"; version = "1.59.0";
    url = "https://clients2.googleusercontent.com/crx/blobs/AVFY1MNWCG6jamFllwbeUoDlun_HY7GO9bk_t-pnPvBqi5uw44Cx3M21ZUzvx3c3bbZt8e9nSF8sSC1_0R8K-Rw4oNO3c-rd4clXsDFhD44R2kDeioy5UZO1jsoOK5MIMl4AxlKa5XS71w5Au5IHbzMzNUJNNxjUAQ76/NOMAHJPLLNBCPBGGNPIEHIECFBJMCAEO_1_59_0_0.crx";
    hash = "sha256-4I8m92KZhF6mkXsoRjdfwHEqkNTsdqmHWmIKcgjJeg8="; }

  # SingleFile: saves a page as one self-contained HTML file. Its 4.7 KB
  # `profile___Default_Settings__` blob is a full manifest of every option and
  # would freeze the extension at the version it was measured on, so only the
  # parallelism (which matters on a laptop) is pinned here.
  { name = "single-file"; id = "mpiodijhokgodhhofbcjdecpffjipkle"; version = "1.44.0";
    url = "https://clients2.googleusercontent.com/crx/blobs/ARGaeZJBympE7umv-jaMHYn_z-JfLMPmznKFDYy6fw-L0t8D2cRauzrmC7E81Azz0qT2Tc6P4y_PLB58hn4hHaaId3Q9QINKrAHKPo6XM--P92Qy-qS5uMgJkHpMCs_UVegAxlKa5ak0t7cMS13_p9NbJtlmHc9TUqwy/MPIODIJHOKGODHHOFBCJDECPFFJIPKLE_1_44_0_0.crx";
    hash = "sha256-yBAbx3k7VifRtZ+ZrrKtSB8OPQ1VgLd19bC3L/k+Emc=";
    probe = "src/ui/pages/options.html";
    settings.local = {
      maxParallelWorkers = 8;
      processInForeground = false;
      externalCaptureAllowedExtensionIds = [ ];
      externalCaptureDeniedExtensionIds = [ ];
    }; }

  # Refined GitHub: the GitHub UI fixes marc relies on. Its options are one
  # lz-string compressed blob (`sync.options`), unreadable and version-bound:
  # configured from its own options page, so nothing is owned here.
  { name = "refined-github"; id = "hlepfoohegkhhmjieoechaddaejaokhf"; version = "26.11.6";
    url = "https://clients2.googleusercontent.com/crx/blobs/AVFY1MPSmOkjMkEF7SNwjVuClY0ULS0yBlOZLj6fV1em4aq47AWiwukd8TEx--TGstaGEL9LxX4jHiHqB2sB51NpkHGuEW0uTe2m8mls1LsOUoJ9Qa17Ku0Br25aBXldVf4AxlKa5e-8oonXImolRSWAgbfMPgR4MzCD/HLEPFOOHEGKHHMJIEOECHADDAEJAOKHF_26_11_6_0.crx";
    hash = "sha256-02S39HJ5fSmV7DihXwv1U7WxtFTtcerxI15Req/wCpo="; }

  # Return YouTube Dislike: puts the dislike count back. Rendering preferences
  # only; no account, and votes are not submitted.
  { name = "return-youtube-dislike"; id = "gebbhagfogifgggkldgodflihgfeippi"; version = "4.1.7";
    url = "https://clients2.googleusercontent.com/crx/blobs/AVFY1MMh5CN0tlrKTmO-ooVERtKhSPqHfawyg8OnCba2c5wX3wyOsTdW1blMLlJzviAjrbcvwjPnDbn2f45w4gThLlWtIozsLcSAQpRAETRLRoE-voKvJ0g5y21kPrWHeSI2AMZSmuXsC04KSKNGFmklgRWzegg9K9uurg/GEBBHAGFOGIFGGGKLDGODFLIHGFEIPPI_4_1_7_0.crx";
    hash = "sha256-7Yos4N+2GIpAZtyQfbrEb0NWEw30UC/Du9zHqWWxE4M=";
    probe = "popup.html";
    settings.sync = {
      colorTheme = false;
      coloredBar = false;
      coloredThumbs = false;
      disableLogging = true;
      disableVoteSubmission = false;
      hideClutterButtons = false;
      hidePremiumTeaser = false;
      numberDisplayFormat = "compactShort";
      numberDisplayReformatLikes = false;
      showTooltipPercentage = false;
      tooltipPercentageMode = "dash_like";
    }; }

  # --- ported from Zen, same publisher as the Firefox add-on --------------
  # The seven below keep their preferences extension-side for now (nothing
  # owned, so `check` reports them trivially in sync). `chromium-hermes-extseed
  # dump` prints what they hold once the browser has loaded them; add a `probe`
  # and a `settings` block here the day one of them must be pinned.
  #
  # Floccus: bookmark sync, needs a server/account set up per device.
  { name = "floccus"; id = "fnaicdffflnofjppbagibeoednhnbjhg"; version = "5.14.0";
    url = "https://clients2.googleusercontent.com/crx/blobs/AVFY1MO00OUs57sESGCKGm1qrebYs_W428uDGkjpfIFVS3aCHAUk4AySgCJxsN5YfemJXjZ8ch5m_zR59u1pqSLYIlb61EkxA4yiHzSRem3tLtMLRgJ9EDFnUbX6MFaXM7iLAMZSmuWJGl9MCRK_-c8dN8IdtCaPbd5FNA/FNAICDFFFLNOFJPPBAGIBEOEDNHNBJHG_5_14_0_0.crx";
    hash = "sha256-DX55vsJsPWkrmkLnL33NQSCpNzQi7iJCZ9TGqY8K45s="; }
  # Auto Tab Discard: the `browser.tabs.unloadOnLowMemory` of Zen, explicit.
  { name = "auto-tab-discard"; id = "jhnleheckmknfcgijgkadoemagpecfol"; version = "0.7.7";
    url = "https://clients2.googleusercontent.com/crx/blobs/AVFY1MOoCE7R-EmKIlNbHi8fYr-iAcY95Et_t3LZ-wyA9tyfLfNEfrySj6Bw-mCx5hS9_P_J0F1zsOKNxBQZynlJKd6sZxGfobgCnKPpXRCwtafrBXxyMcGDHLS_4_diz4sAxlKa5RLAwD2g9lMXSGH0D_uHRaFsFGho/JHNLEHECKMKNFCGIJGKADOEMAGPECFOL_0_7_7_0.crx";
    hash = "sha256-tHPU12CEUCxHGpvQlNO0edq3bZKe80Q8LXdocbKCHYg="; }
  # Spoof Timezone: anti-fingerprinting, a timezone override per tab.
  { name = "spoof-timezone"; id = "kcabmhnajflfolhelachlflngdbfhboe"; version = "0.5.0";
    url = "https://clients2.googleusercontent.com/crx/blobs/AVFY1MOw5eK2xGdSMliQ1vInZ6vuTCM3u_GW15U-sfdcZ_lYUQFDdhsCpmuT28vm9rZ5KgyklZXab3xsox50pzpGfCSUSUB0njTQNVpTQCIxEiZR3pyyGuTSQQHDIXDabMEAxlKa5Qat55dwKwZvhsYSNGonnIDCp0XG/KCABMHNAJFLFOLHELACHLFLNGDBFHBOE_0_5_0_0.crx";
    hash = "sha256-jsv85ZDA2XHz+c+r9e5puwvibbX/3BV3LPOWWc3XCrM="; }
  # Tab Session Manager: saved sessions, the Zen add-on of the same name.
  { name = "tab-session-manager"; id = "iaiomicjabeggjcfkbimgmglanimpnae"; version = "7.4.0";
    url = "https://clients2.googleusercontent.com/crx/blobs/AVFY1MPZjipKFCkJ1oFiOVHyc5wd1Lo1lBBTk94xmkAcNv8XBHgxfXgn4VHEQ6D2SEh0Kf_xn32yd7N5g9GhvyUEgAjfIySQ6EZnLr03lGvHEkcD0OUlnKfZDKIVz4iT6FoAxlKa5VAZF8m0jWv1bDM4XoUdI0MqlwEY/IAIOMICJABEGGJCFKBIMGMGLANIMPNAE_7_4_0_0.crx";
    hash = "sha256-9r9lRHTJ8/jtme/HlcOnVPUkuW2ybaxkn+7Jey2ibSQ="; }
  # Enhanced GitHub: per-file download and copy buttons.
  { name = "enhanced-github"; id = "anlikcnbgdeidpacdbdljnabclhahhmd"; version = "6.0.0";
    url = "https://clients2.googleusercontent.com/crx/blobs/AVFY1MOltKUcV04JKjhEvumIuK0Lxi6bCLT73LlC6PVf4j76E-8lAltT7vq2LHK1eTcezaHTA26gnD9GKnrSZa1acAyudEhSYbbCkEotpgNzU03xY_DckRgzkPTPPrJ9-zoAxlKa5YpY2lNqLK5ZT1lxpqkWCIwY3EUB/ANLIKCNBGDEIDPACDBDLJNABCLHAHHMD_6_0_0_0.crx";
    hash = "sha256-T+i6hJixF/jBaP1OCficOjRZO2SQnrGvYQ0UHgdSfOA="; }
  # Export Tabs URLs: dump the URLs of the open tabs.
  { name = "export-tabs-urls"; id = "jfcmbgcnangoalgpopaakignejjfpcmo"; version = "0.2.14";
    url = "https://clients2.googleusercontent.com/crx/blobs/AVFY1MN1WrGSlFIMXngZrgpLLQ_Zt6Q1CBJGLdpTckxu6AscXyiEDG7UrEsOzvuZSKng_rJoEZUWNxGjpDLRJL1DM2S95-feQ3xecIjGW9ooBYWKYyIkJjAYEhvZ4vLx6FwAxlKa5ZSXHyPrPW6uCyBimz2nSFIZCz_u/JFCMBGCNANGOALGPOPAAKIGNEJJFPCMO_0_2_14_0.crx";
    hash = "sha256-AbzP3czBZKqncNSlECn7RMFjjoIlW4YZUGKokKw0pV4="; }
  # Linkwarden: sends a link to marc's Linkwarden instance, so it needs the
  # server URL and token entered once in its options page (not a Nix secret).
  { name = "linkwarden"; id = "pnidmkljnhbjfffciajlcpeldoljnidn"; version = "1.5.7";
    url = "https://clients2.googleusercontent.com/crx/blobs/AVFY1MM2IZ_bkTN_y-31V33320LKrQjXLkLk_N894VxsnuE8ZKRextzLloa3ZjOxqnZ-i62KkMPowWzZNiKXitRInNGK6uIUMfX9lea2EOOWSgkIaKBNlBq8JWRFy7GBGukAxlKa5fm3QKSmkEZl7I1C8_sTJAkQexiJ/PNIDMKLJNHBJFFFCIAJLCPELDOLJNIDN_1_5_7_0.crx";
    hash = "sha256-N42c7VmxVW9qxkgB3MXR8PL6kJoTxPOwFv+hueHDkTw="; }
]
