{
  config,
  pkgs,
  inputs,
  ...
}: let
  # Short names of the internal proxy (modules/intra-hosts.nix) plus the public
  # names the same proxy serves (modules/public-hosts.nix): DERIVED, so a name
  # added to the proxy needs no second edit in this file.
  intraNames = pkgs.lib.concatStringsSep " "
    (pkgs.lib.attrNames (import ../../modules/intra-hosts.nix));
  publicNames = pkgs.lib.concatStringsSep " "
    (pkgs.lib.attrNames (import ../../modules/public-hosts.nix));
  # macOS keyboard remapping, in ONE place: `hidutil property --set
  # UserKeyMapping` REPLACES the whole array, so every mapping must be listed
  # together or it is silently dropped (the "keyboard" activation script of
  # nix-darwin rewrites the array with the Caps Lock pair alone, hence the
  # re-application at the end of the activation below).
  #   30064771129 = 0x700000039 Caps Lock -> 30064771113 = 0x700000029 Escape
  #   30064771299 = 0x7000000E3 left Command -> 30064771303 = 0x7000000E7 right Command
  userKeyMapping = ''{"UserKeyMapping":[{"HIDKeyboardModifierMappingSrc":30064771129,"HIDKeyboardModifierMappingDst":30064771113},{"HIDKeyboardModifierMappingSrc":30064771299,"HIDKeyboardModifierMappingDst":30064771303}]}'';
  # Pangolin VPN client for macOS: extracted from the official .dmg (fosrl/apple).
  # Update: bump version + hash (`nix store prefetch-file --json <url>`).
  pangolin-client = pkgs.stdenvNoCC.mkDerivation {
    pname = "pangolin-client";
    version = "0.12.1";
    src = pkgs.fetchurl {
      url = "https://github.com/fosrl/apple/releases/download/mac-0.12.1/Pangolin_Installer_0.12.1.dmg";
      hash = "sha256-RETTcY6f6kqsyNrEKOToyPq/GAHu1ujY6pjzcKevgEA=";
    };
    nativeBuildInputs = [pkgs.undmg];
    sourceRoot = ".";
    unpackPhase = "undmg $src";
    installPhase = ''
      mkdir -p $out/Applications
      cp -R *.app $out/Applications/
    '';
    meta = {
      description = "Pangolin client (zero-trust VPN) for macOS";
      homepage = "https://pangolin.net";
      platforms = pkgs.lib.platforms.darwin;
    };
  };
  # OmniWM (niri-like tiling WM, macOS 26+ on Apple Silicon): the nixpkgs
  # package is not in the pinned 26.05 branch yet, so here is the same
  # derivation as pkgs/by-name/om/omniwm/package.nix (unstable). Update: bump
  # version + hash (`nix store prefetch-file --json <zip url>`).
  # bsdtar, not unzip: unzip breaks the .app code signature.
  omniwm = pkgs.stdenvNoCC.mkDerivation {
    pname = "omniwm";
    # Canary of main (0.9.6 + the Niri animation fixes, OmniWM issue #1628).
    # Back to stable: next release after 0.9.6. The version string must change
    # with every canary, it is what triggers the copy to /Applications below.
    version = "0.9.6-canary-20261224";
    src = pkgs.fetchurl {
      url = "https://github.com/OmniNull/OmniWM/releases/download/canary-20261224-0413-51506611670-1/OmniWM-canary-canary-20261224-0413-51506611670-1.zip";
      hash = "sha256-pvGeA9FAwBopvIdV2+B/axiTnLwwRirtIW816reBNWw=";
    };
    sourceRoot = "OmniWM.app";
    unpackCmd = "bsdtar -xf \"$curSrc\"";
    nativeBuildInputs = [pkgs.libarchive];
    installPhase = ''
      mkdir -p $out/Applications/OmniWM.app $out/bin
      cp -R . $out/Applications/OmniWM.app
      ln -s $out/Applications/OmniWM.app/Contents/MacOS/OmniWM $out/bin/OmniWM
      ln -s $out/Applications/OmniWM.app/Contents/MacOS/omniwmctl $out/bin/omniwmctl
    '';
    meta = {
      description = "Niri and Hyprland inspired tiling window manager for macOS";
      homepage = "https://github.com/OmniNull/OmniWM";
      platforms = ["aarch64-darwin"];
    };
  };
  # Moonlight client for macOS: streams the Sunshine hosts (laptop, deck)
  # over the tailnet. Extracted from the official .dmg, same pattern as
  # Pangolin above. Update: bump version + hash.
  moonlight = pkgs.stdenvNoCC.mkDerivation {
    pname = "moonlight";
    version = "6.2.0";
    src = pkgs.fetchurl {
      url = "https://github.com/moonlight-stream/moonlight-qt/releases/download/v6.2.0/Moonlight-6.2.0.dmg";
      hash = "sha256-Q2F+UhDVOWj8+0pGUm0WJakFbG/pfnMWc8MRk9rndvw=";
    };
    # hdiutil, not undmg or 7z: undmg rejects this dmg layout and the
    # pinned nixpkgs has no sevenzip/p7zip for darwin.
    sourceRoot = ".";
    unpackPhase = ''
      mkdir -p dmg-mount
      /usr/bin/hdiutil attach -nobrowse -readonly -mountpoint dmg-mount $src
      cp -R dmg-mount/*.app .
      /usr/bin/hdiutil detach dmg-mount
    '';
    installPhase = ''
      mkdir -p $out/Applications
      cp -R *.app $out/Applications/
    '';
    meta = {
      description = "Moonlight client (game streaming from Sunshine hosts)";
      homepage = "https://moonlight-stream.org";
      platforms = pkgs.lib.platforms.darwin;
    };
  };
  # Komai Matrix client: desktop-first fork of Nheko rebuilt on the Rust
  # matrix-sdk, extracted from the official arm64 dmg, same pattern as
  # Moonlight above. Update: bump version + hash.
  komai = pkgs.stdenvNoCC.mkDerivation {
    pname = "komai";
    version = "2026.12.18.0";
    src = pkgs.fetchurl {
      url = "https://github.com/etkecc/komai/releases/download/v2026.12.18.0/komai-2026.12.18.0-macos-arm64.dmg";
      hash = "sha256-z7fh/ByW6vdqL6Trwy2e4j+v+wMIiC/F88lEQ2couMk=";
    };
    sourceRoot = ".";
    unpackPhase = ''
      mkdir -p dmg-mount
      /usr/bin/hdiutil attach -nobrowse -readonly -mountpoint dmg-mount $src
      cp -R dmg-mount/*.app .
      /usr/bin/hdiutil detach dmg-mount
    '';
    installPhase = ''
      mkdir -p $out/Applications
      cp -R *.app $out/Applications/
    '';
    meta = {
      description = "Native Matrix client (fork of Nheko on the Rust matrix-sdk)";
      homepage = "https://komai.chat";
      platforms = ["aarch64-darwin"];
    };
  };
  # Tesseract Matrix client: native shells on the matrix-rust-sdk, extracted
  # from the official arm64 dmg, same pattern as Moonlight above. Update:
  # bump version + hash. Note: needs a homeserver with Sliding Sync.
  tesseract = pkgs.stdenvNoCC.mkDerivation {
    pname = "tesseract";
    version = "0.9.10";
    src = pkgs.fetchurl {
      url = "https://github.com/surakin/tesseract/releases/download/v0.9.10/Tesseract-0.9.10-arm64.dmg";
      hash = "sha256-DLqHlBYzAzi8bp96K9Pl/3g2RvpHVpjnvn2bwtDeEg4=";
    };
    sourceRoot = ".";
    unpackPhase = ''
      mkdir -p dmg-mount
      /usr/bin/hdiutil attach -nobrowse -readonly -mountpoint dmg-mount $src
      cp -R dmg-mount/*.app .
      /usr/bin/hdiutil detach dmg-mount
    '';
    installPhase = ''
      mkdir -p $out/Applications
      cp -R *.app $out/Applications/
    '';
    meta = {
      description = "Native Matrix client on the matrix-rust-sdk";
      homepage = "https://github.com/surakin/tesseract";
      platforms = ["aarch64-darwin"];
    };
  };
  # Mactrix Matrix client: native macOS (SwiftUI) on the matrix-rust-sdk,
  # shipped as a zipped .app. bsdtar, not unzip: unzip breaks the .app code
  # signature (same reason as OmniWM above). Update: bump version + hash.
  mactrix = pkgs.stdenvNoCC.mkDerivation {
    pname = "mactrix";
    version = "0.7.0";
    src = pkgs.fetchurl {
      url = "https://github.com/viktorstrate/mactrix/releases/download/v0.7.0/Mactrix.app.zip";
      hash = "sha256-dPl0wuDyXbK0t+Zfi9fitMIzbJIKwhcDvgzh3nTSIwk=";
    };
    sourceRoot = "Mactrix.app";
    unpackCmd = "bsdtar -xf \"$curSrc\"";
    nativeBuildInputs = [pkgs.libarchive];
    installPhase = ''
      mkdir -p $out/Applications/Mactrix.app
      cp -R . $out/Applications/Mactrix.app
    '';
    meta = {
      description = "Native macOS Matrix client (SwiftUI, matrix-rust-sdk)";
      homepage = "https://github.com/viktorstrate/mactrix";
      platforms = ["aarch64-darwin"];
    };
  };
  # Orca (parallel coding agents): signed .app from the official zip, same
  # version as the Linux hosts (modules/home/orca/release.nix).
  orcaRelease = import ../../modules/home/orca/release.nix;
  orca = pkgs.stdenvNoCC.mkDerivation {
    pname = "orca-ide";
    inherit (orcaRelease) version;
    src = pkgs.fetchurl {
      url = "https://github.com/stablyai/orca/releases/download/v${orcaRelease.version}/Orca-${orcaRelease.version}-arm64-mac.zip";
      hash = orcaRelease.darwinHash;
    };
    sourceRoot = "Orca.app";
    unpackCmd = "bsdtar -xf \"$curSrc\"";
    nativeBuildInputs = [pkgs.libarchive];
    # Any fixup (strip, shebangs) would break the code signature.
    dontFixup = true;
    installPhase = ''
      mkdir -p $out/Applications/Orca.app
      cp -R . $out/Applications/Orca.app
    '';
    meta = {
      description = "IDE for running coding agents in parallel git worktrees";
      homepage = "https://orca.dev";
      platforms = ["aarch64-darwin"];
    };
  };
  # Zen Browser: signed upstream .app, from the mac-only flake input. The
  # profile (prefs, add-ons) is modules/home-mac/zen-browser.
  zen = inputs.zen-browser-darwin.packages.aarch64-darwin.beta;
in {
  imports = [
    inputs.home-manager.darwinModules.home-manager

    # Dock declaratif (epingles + reglages) : profiles/macos/dock.nix.
    ./dock.nix

    # "Claude 2": second Claude Desktop, own account and indigo icon.
    ./claude-2

    # Capi.app: desktop window over capi.intra.marcpartensky.com.
    ./capi

    # ygg-mesh private network on macOS (yggdrasil daemon + tor client):
    # see services/ygg-mesh/darwin.nix; /etc/yggdrasil.conf to create once.
    ../../services/ygg-mesh/darwin.nix

    # Claude Code confined to the launched directory: managed settings in
    # /Library/Application Support/ClaudeCode (unoverridable by a repo)
    # + pinned recent binary. modules/claude-code-confine.nix, shared
    # with NixOS (the laptop there, /etc/claude-code here).
    ../../modules/claude-code-confine.nix


    # inputs.sops.nixosModules.sops  # Included in sopswarden

    # ../../services/wg-quick

    # Reverse SSH tunnel Mac -> rack (launchd agent): exposes the Mac's sshd
    # on 127.0.0.1:2223 of the VPS, so that tower (or marc) can reach the Mac outside
    # LAN. The Mac's key is already authorized for root@rack.
    ../../modules/home-mac/autossh

    # Ungoogled-Chromium "agent" replaced modules/home-mac/chrome-hermes
    # (Google Chrome + CDP Extensions.loadUnpacked on every start) on
    # 30/11/2026: de-Googled, marc's Zen prefs carried by the managed
    # policies, and --load-extension works so the addons are declarative.
    # The module itself lives in modules/home/chromium-hermes (imported by
    # home-manager.users.marc, cf users/mac/home.nix, and shared with the
    # laptop and the deck); modules/home-mac/chrome-hermes is left for
    # reference but no longer imported.

    # Marionette removed everywhere on 15/11/2026: no launchd agent
    # launches Firefox with --marionette anymore (measured: a Firefox --marionette advertises
    # navigator.webdriver=true permanently, even with no client attached). The
    # browser driving goes through the Chrome MCP Server extension on the tower side
    # (mcpServers.chrome-mac, tunnel 19236 -> 12306).
  ];

  environment.systemPackages = [
    inputs.nix-darwin.packages.aarch64-darwin.darwin-rebuild
    pkgs.vim
    pkgs.neovim
    pkgs.git
    pkgs.jujutsu
    pkgs.jjui
    pkgs.eternal-terminal
    # Native Touch ID (LocalAuthentication) used as the root approval channel
    # by the Hermes broker on the Mac (see services/hermes-broker).
    (import ./hermes-touch-id {inherit pkgs;})
  ];

  nixpkgs.config.allowUnfree = true;
  networking.hostName = "macos";

  # --- Nix: flakes and trusted users -------------------------
  # The Mac builds Winnie via `nix develop` (see modules/home-mac/winnie): the
  # flakes must be enabled in /etc/nix/nix.conf, not just passed on
  # the command line, and marc must be trusted-user so that the client can
  # fetch substitutes or override a local option.
  nix.settings = {
    experimental-features = ["nix-command" "flakes"];
    trusted-users = ["root" "@admin"];
  };

  # services.nix-daemon.enable = true;  <- delete this line

  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    extraSpecialArgs = {inherit inputs;};
    backupFileExtension = "bak";
    users.marc = import ../../users/mac/home.nix;
  };

  # darwin-configuration.nix or flake.nix -> darwinConfigurations
  system.keyboard = {
    enableKeyMapping = true;
    remapCapsLockToEscape = true;
  };

  # --- Keyboard: the left Command must behave as the right one ------------
  # TigerVNC's macOS client deliberately swaps the modifiers, because on macOS
  # Option is a COMPOSE key (Option+E = e-acute, Option+Space = non-breaking
  # space), not an Alt: it is therefore sent as Mode_switch / ISO_Level3_Shift
  # (the AltGr keysyms), which is the correct equivalent on the server side.
  # That leaves no Alt for the X11/Wayland window-manager shortcuts, so the
  # LEFT Command is sent as Alt_L (the reflex "Cmd+Tab switches windows" keeps
  # working on a Linux desktop), and the RIGHT Command as Super_L (the Windows
  # key, the same convention as Parallels and VMware Fusion). Documented in the
  # TigerVNC wiki and issues #721 / #1007; the mapping is NOT configurable in
  # the client.
  # Consequence for niri: its mod-key is Super, so the left Cmd never triggered
  # a bind (Cmd+Space arrived as Alt+Space, hence no overview).
  # hidutil remaps the left Command to the right Command at the HID level, and
  # macOS makes no difference between the two (no effect on any other app), so
  # TigerVNC now sends Super_L for both keys. Two re-applications, because the
  # HID property is runtime state: it does not survive a reboot, and the
  # "keyboard" script of every activation rewrites it with the Caps Lock pair.
  # postActivation = the hook nix-darwin runs after every other script (it was
  # named extraPostActivation before, hence the assertion error if you use it).
  system.activationScripts.postActivation.text = ''
    /usr/bin/hidutil property --set '${userKeyMapping}' > /dev/null
  '';
  launchd.user.agents.cmd-left-as-right = {
    serviceConfig = {
      ProgramArguments = ["/usr/bin/hidutil" "property" "--set" userKeyMapping];
      RunAtLoad = true;
      StandardOutPath = "/tmp/hidutil-cmd-left-as-right.log";
      StandardErrorPath = "/tmp/hidutil-cmd-left-as-right.err";
    };
  };

  system.primaryUser = "marc";

  # --- Incoming SSH: Remote Login + keys -----------------------------------
  # Enables sshd (com.openssh.sshd): nix-darwin writes sshd_config.d and does
  # `launchctl enable + bootstrap` at activation (no systemsetup, which
  # requires Full Disk Access). The hermes@tower key is placed in
  # /Users/marc/.ssh/authorized_keys by users/mac/home.nix (home.activation).
  # Reachability: direct LAN (tower and the Mac are on 192.168.1.0/24);
  # outside LAN via the reverse autossh tunnel (modules/home-mac/autossh) that
  # tower reaches via `ssh -J rack -p 2223 marc@localhost`.
  services.openssh = {
    enable = true;
    # Reachability is expected to LAST, so sshd must not be able to wedge
    # itself. Measured on 13/12/2026: the Mac was awake (`:5000` AirPlay
    # answering 403, `:5900` RFB banner served) but every path -- tailnet,
    # home LAN, reverse tunnel -- got the TCP accepted and then an RST before
    # any SSH banner, from two different clients, i.e. sshd was holding dead
    # sessions. The upstream defaults are the culprits:
    #   - ClientAlive* = 0 on NixOS/darwin means "never probe", so a session
    #     whose client vanished (lid closed, Wi-Fi change, killed ssh) holds a
    #     slot forever: 90 s of silence now kills it;
    #   - LoginGraceTime 120 s x MaxStartups 10 lets ten half-open handshakes
    #     block the daemon for two minutes: 20 s and a 3-field MaxStartups
    #     make it throttle (30 random drops at 30 starts, hard cap 200) instead
    #     of refusing everything;
    #   - MaxSessions/MaxAuthTries bound what one peer can hold.
    # Server side keepalive also lets tower's ControlMaster detect a dead Mac
    # instead of hanging on a half-dead socket.
    extraConfig = ''
      ClientAliveInterval 30
      ClientAliveCountMax 3
      LoginGraceTime 20
      MaxStartups 30:30:200
      MaxSessions 30
      MaxAuthTries 4
    '';
  };

  # --- Tailscale (headscale mesh, controller on the anywhere VPS) ---------
  # Do not configure anything DNS-side: headscale pushes to all tailnet nodes
  # the AdGuard resolver (services/adguard, on anywhere and tower), so the
  # Mac is filtered like the other devices and follows resolver
  # changes without a rebuild.
  # WARNING, two conditions for this to really bite:
  #  - headscale must have `override_local_dns = true` AND nameservers:
  #    without that it pushes NOTHING (check `tailscale dns status`, section
  #    "Resolvers"; "no resolvers configured" = zero filtering);
  #  - nix-darwin applies overrideLocalDns ONLY to the network services
  #    listed in `networking.knownNetworkServices`: empty, it warns
  #    "dns servers will not be configured" and macOS keeps its DNS.
  services.tailscale = {
    enable = true;
    # Applies 100.100.100.100 (MagicDNS) on the services below. To
    # be enabled only once headscale really provides resolvers,
    # otherwise macOS depends on tailscaled to resolve everything.
    overrideLocalDns = true;
    # `magicDNS` was removed from the nix-darwin options (eval assertion:
    # "no longer has any effect"): keeping it made ALL
    # darwin-rebuild fail, so the Mac stayed without tailscaled. Removed on 14/11.
  };

  # nix-darwin applies overrideLocalDns ONLY to the network services listed here:
  # without this list, macOS keeps its manual DNS (100.64.0.3, 1.1.1.1) and the
  # tailnet names (*.ts.marcpartensky.com) are resolved by the public
  # resolver, where the wildcard *.marcpartensky.com sends them to the VPS. That is what
  # makes `ssh tower` (by name) and MagicDNS usable on the Mac.
  networking.knownNetworkServices = [
    "Wi-Fi"
    "USB 10/100/1000 LAN"
    "AX88179A"
  ];

  # --- Permanence of the tailnet connection ------------------------------
  # nix-darwin only sets RunAtLoad on the daemon: if tailscaled dies
  # (crash, OOM, brutal network cut), launchd does NOT restart it and the Mac
  # stays off the tailnet until the next reboot. KeepAlive makes it
  # restart on its own, and the state (/Library/Tailscale) makes it resume the SAME
  # node, without re-enrollment. Tested on 16/11: `launchctl kickstart -k` returns
  # 100.64.0.5 in 2 s.
  # Remains out of reach: machine sleep (lid closed), where no
  # macOS tailscaled client maintains the tunnel; reconnection in ~1 s on
  # wake.
  launchd.daemons.tailscaled.serviceConfig.KeepAlive = true;

  # Free the 3- and 4-finger swipes for OmniWM, which gives them their niri
  # meaning (modules/home-mac/omniwm: columns, workspaces, overview). Left on,
  # macOS also fires Mission Control / App Expose / the Spaces swipe.
  # Mission Control stays on Cmd+Shift+M. Takes effect after a new login.
  # The per-host copy of these keys is written by modules/home-mac/omniwm.
  system.defaults.trackpad = {
    TrackpadThreeFingerHorizSwipeGesture = 0;
    TrackpadThreeFingerVertSwipeGesture = 0;
    TrackpadFourFingerHorizSwipeGesture = 0;
    TrackpadFourFingerVertSwipeGesture = 0;
    TrackpadFourFingerPinchGesture = 0;
    # niri: touchpad.tap (niri-flake default): one finger = click, two = right click
    Clicking = true;
    TrackpadRightClick = true;
  };
  system.defaults.dock = {
    showMissionControlGestureEnabled = false;
    showAppExposeGestureEnabled = false;
  };

  # deactivated
  homebrew = {
    enable = false;
    onActivation = {
      autoUpdate = true;
      cleanup = "zap"; # removes packages not listed
      upgrade = true;
    };

    brews = [
      "mas" # packages CLI homebrew
    ];

    casks = [
      "librewolf"
      "rqbit"
    ];

    masApps = {
      # App Store (requires mas)
      "Xcode" = 497799835;
    };
  };

  # Copies the app into /Applications at each activation: an app with
  # a network extension must not run from a symlink of the Nix store.
  system.activationScripts.pangolin-client.text = ''
    rm -rf /Applications/Pangolin.app
    cp -R ${pangolin-client}/Applications/Pangolin.app /Applications/
  '';

  # --- SwiftBar: host of the menu bar item (modules/home-mac/statusbar) -----
  # macOS resolves the bundle (Info.plist + LSUIElement + code signature) from
  # the executable path, and SwiftBar's Sparkle updater refuses to start from a
  # read-only store path, so the .app is copied. The stamp keeps the copy
  # idempotent: the app is only replaced (and restarted) when nixpkgs bumps the
  # version, never on a config-only switch.
  #
  # nix-darwin only runs a FIXED set of activation scripts (preActivation,
  # extraActivation, ..., postActivation: see modules/system/activation-scripts.nix
  # in nix-darwin); an arbitrary `system.activationScripts.<name>` evaluates but
  # is never emitted into `activate`. `extraActivation` runs before the launchd
  # steps, so the bundle exists before the agent tries to start it.
  system.activationScripts.extraActivation.text = ''
    stamp=/Applications/.swiftbar-nix-version
    want="${pkgs.swiftbar.version}"
    if [ "$(/bin/cat "$stamp" 2>/dev/null)" != "$want" ]; then
      /usr/bin/pkill -x SwiftBar 2>/dev/null || true
      /bin/rm -rf /Applications/SwiftBar.app
      /bin/cp -R ${pkgs.swiftbar}/Applications/SwiftBar.app /Applications/
      /bin/echo "$want" > "$stamp"
    fi

    # --- OmniWM (tiling WM, replaces Paneru: modules/home-mac/omniwm) --------
    # Same reason as SwiftBar: Accessibility and Input Monitoring are granted
    # per bundle path, so the .app has to live in /Applications. The agent that
    # runs it is declared in modules/home-mac/omniwm (launchd.agents.omniwm).
    stamp=/Applications/.omniwm-nix-version
    want="${omniwm.version}"
    if [ "$(/bin/cat "$stamp" 2>/dev/null)" != "$want" ]; then
      /usr/bin/pkill -x OmniWM 2>/dev/null || true
      /bin/rm -rf /Applications/OmniWM.app
      /bin/cp -R ${omniwm}/Applications/OmniWM.app /Applications/
      /bin/echo "$want" > "$stamp"
    fi

    # --- Moonlight (streaming client for the Sunshine hosts) --------------
    stamp=/Applications/.moonlight-nix-version
    want="${moonlight.version}"
    if [ "$(/bin/cat "$stamp" 2>/dev/null)" != "$want" ]; then
      /usr/bin/pkill -x Moonlight 2>/dev/null || true
      /bin/rm -rf /Applications/Moonlight.app
      /bin/cp -R ${moonlight}/Applications/Moonlight.app /Applications/
      /bin/echo "$want" > "$stamp"
    fi

    # --- Komai (Matrix client, Rust matrix-sdk core) ------------------------
    stamp=/Applications/.komai-nix-version
    want="${komai.version}"
    if [ "$(/bin/cat "$stamp" 2>/dev/null)" != "$want" ]; then
      /usr/bin/pkill -x komai 2>/dev/null || true
      /bin/rm -rf /Applications/komai.app
      /bin/cp -R ${komai}/Applications/komai.app /Applications/
      /bin/echo "$want" > "$stamp"
    fi

    # --- Tesseract (Matrix client, matrix-rust-sdk) --------------------------
    stamp=/Applications/.tesseract-nix-version
    want="${tesseract.version}"
    if [ "$(/bin/cat "$stamp" 2>/dev/null)" != "$want" ]; then
      /usr/bin/pkill -x Tesseract 2>/dev/null || true
      /bin/rm -rf /Applications/Tesseract.app
      /bin/cp -R ${tesseract}/Applications/Tesseract.app /Applications/
      /bin/echo "$want" > "$stamp"
    fi

    # --- Mactrix (native macOS Matrix client, matrix-rust-sdk) ----------------
    stamp=/Applications/.mactrix-nix-version
    want="${mactrix.version}"
    if [ "$(/bin/cat "$stamp" 2>/dev/null)" != "$want" ]; then
      /usr/bin/pkill -x Mactrix 2>/dev/null || true
      /bin/rm -rf /Applications/Mactrix.app
      /bin/cp -R ${mactrix}/Applications/Mactrix.app /Applications/
      /bin/echo "$want" > "$stamp"
    fi

    # --- Orca (IDE for parallel coding agents) --------------------------------
    stamp=/Applications/.orca-nix-version
    want="${orca.version}"
    if [ "$(/bin/cat "$stamp" 2>/dev/null)" != "$want" ]; then
      /usr/bin/pkill -x Orca 2>/dev/null || true
      /bin/rm -rf /Applications/Orca.app
      /bin/cp -R ${orca}/Applications/Orca.app /Applications/
      /bin/echo "$want" > "$stamp"
    fi

    # --- Zen Browser (profile: modules/home-mac/zen-browser) ------------------
    # The flake names the bundle "Zen Browser (Beta).app"; installed under the
    # upstream name, which the Dock pin uses (dock.nix). SIGTERM is a clean quit
    # for Gecko, but give it time to exit before its bundle is replaced.
    stamp=/Applications/.zen-nix-version
    want="${zen.version}"
    if [ "$(/bin/cat "$stamp" 2>/dev/null)" != "$want" ]; then
      /usr/bin/pkill -x zen 2>/dev/null || true
      for _ in 1 2 3 4 5 6 7 8 9 10; do
        /usr/bin/pgrep -x zen >/dev/null || break
        /bin/sleep 1
      done
      /bin/rm -rf /Applications/Zen.app
      /bin/cp -R "${zen}/Applications/${zen.applicationName}.app" /Applications/Zen.app
      /bin/echo "$want" > "$stamp"
    fi

    # Paneru (Homebrew, replaced by OmniWM on 07/12/2026) and the leftovers of
    # the old yabai/skhd setup only hijack hotkeys now: remove them so a single
    # WM owns the keyboard. They are not part of the nix config anymore.
    /bin/launchctl bootout "gui/$(/usr/bin/id -u marc)/com.github.karinushka.paneru" 2>/dev/null || true
    /bin/rm -f "/Users/marc/Library/LaunchAgents/com.github.karinushka.paneru.plist"
    /bin/launchctl bootout "gui/$(/usr/bin/id -u marc)/com.koekeishiya.skhd" 2>/dev/null || true
    /bin/rm -f "/Users/marc/Library/LaunchAgents/com.koekeishiya.skhd.plist"
    /bin/launchctl bootout "gui/$(/usr/bin/id -u marc)/com.koekeishiya.yabai" 2>/dev/null || true
    /bin/rm -f "/Users/marc/Library/LaunchAgents/com.koekeishiya.yabai.plist"
    /usr/bin/pkill -x paneru 2>/dev/null || true
    /usr/bin/pkill -x skhd 2>/dev/null || true
    /usr/bin/pkill -x yabai 2>/dev/null || true
  '';

  # Mandatory Chromium policies of the agent browser (marc's Zen prefs
  # ported, cf modules/home/chromium-hermes/policies.nix). macOS reads them
  # from the managed preferences, i.e. a root-owned plist: like on Linux,
  # Chromium ignores a user-level policies/managed directory.
  # Claude Code confined to the launched directory: managed settings in
  # /Library/Application Support/ClaudeCode (unoverridable by a repo) +
  # pinned recent binary. modules/claude-code-confine.nix, shared with
  # NixOS (the laptop there, /etc/claude-code here).
  my.claudeCodeConfine.enable = true;

  system.activationScripts.chromiumHermesPolicies.text = ''
    install -d -m 755 "/Library/Managed Preferences/marc"
    install -m 644 ${pkgs.writeText "org.chromium.Chromium.plist" (import ../../modules/home/chromium-hermes/policies.nix { inherit (pkgs) lib; homeDirectory = "/Users/marc"; }).plist} "/Library/Managed Preferences/marc/org.chromium.Chromium.plist"
  '';

  # --- Xcode: manual installation, the rest is automatic ------------------
  # Apple forbids redistributing the SDK: Xcode comes from the App Store (no
  # nix package can provide it). Everything after installation is
  # however scriptable, and it is here: developer dir, license, first
  # components. The simulator runtime (~8 GB) is not downloaded
  # silently: `winnie-doctor --fix` handles it on demand.
  system.activationScripts.winnie-xcode.text = ''
    if [ -d /Applications/Xcode.app ]; then
      if [ "$(/usr/bin/xcode-select -p 2>/dev/null || true)" != "/Applications/Xcode.app/Contents/Developer" ]; then
        echo "winnie : xcode-select -> /Applications/Xcode.app" >&2
        /usr/bin/xcode-select -s /Applications/Xcode.app || true
        /usr/bin/xcodebuild -license accept || true
        /usr/bin/xcodebuild -runFirstLaunch || true
      fi
    else
      echo "winnie: Xcode absent (App Store); the macOS build works without it, only winnie-ios requires it" >&2
    fi
  '';

  # --- sudo for the agent: root operations of the Xcode toolchain ---------
  # hermes@tower connects via ssh (marc@mac) and drives the rare root
  # operations of Xcode: switching xcode-select, accepting the license,
  # downloading the simulator runtime. Separate sudoers.d fragment (not
  # security.sudo.extraConfig, already set by the nix-darwin terminfo block).
  # Limited to the three shims: the rest of marc's sudo requires his password.
  environment.etc."sudoers.d/20-hermes-xcode".text = ''
    marc ALL=(root) NOPASSWD: /usr/bin/xcode-select, /usr/bin/xcodebuild, /usr/bin/xcrun
  '';

  system.stateVersion = 6;

  # ---------------------------------------------------------------------------
  # Internal tailnet CA (Smallstep, cf. modules/nixos/intra-ca on tower)
  # ---------------------------------------------------------------------------
  # The OpenSSL bundle (curl, git, Nix programs) and above all the SYSTEM
  # KEYCHAIN, without which Safari and Chrome refuse `https://mesh`.
  #
  # The root certificate lives in sops (secrets/intra-ca-certs.yml), not in the
  # repo: nix-darwin's security.pki.certificateFiles is baked into a derivation
  # at BUILD time and cannot read a rendered secret. The two paths below are the
  # templates rendered by home-manager sops (users/mac/home.nix, explicit
  # `path` values): the bundle for the OpenSSL env of nix tools, the single
  # certificate for the keychain. Apple's own curl reads the keychain, so both
  # halves are covered.
  environment.variables = {
    SSL_CERT_FILE = "/Users/marc/.config/sops-nix/secrets/rendered/intra-ca-bundle.crt";
    NIX_SSL_CERT_FILE = pkgs.lib.mkForce "/Users/marc/.config/sops-nix/secrets/rendered/intra-ca-bundle.crt";
  };
  # ADMIN domain (System.keychain): requires GUI authorization, so it fails
  # from an activation launched via ssh ("SecTrustSettingsSetTrustSettings:
  # The authorization was denied since no user interaction was possible").
  # Non-blocking: the USER domain is enough for marc's Safari and Chrome
  # and installs without a password, by running the same command without -d from
  # a graphical session (verified on 23/11/2026).
  # The `-f` guard matters now that the file is rendered by home-manager: on the
  # first switch the system activation runs BEFORE the user one, so the
  # certificate may not exist yet (the existing chain trust is already in the
  # keychain, so nothing is lost, and the next activation installs it).
  system.activationScripts.intraCaRoot.text = ''
    CA=/Users/marc/.config/sops-nix/secrets/rendered/intra-ca-root.crt
    if [ -f "$CA" ] && ! /usr/bin/security find-certificate -c "Marc Intra Root CA" \
         /Library/Keychains/System.keychain >/dev/null 2>&1; then
      /usr/bin/security add-trusted-cert -d -r trustRoot \
        -k /Library/Keychains/System.keychain "$CA" \
      || echo "intra-ca: admin trust not set (a GUI authorization is required)"
    fi
  '';

  # Touch ID for sudo, LocalAuthentication and pam_reattach: marc wants Touch ID
  # as the root approval channel on the Mac. Does not cover an ssh session
  # (pam_tid abstains when SSH_CONNECTION is set).
  security.pam.services.sudo_local.touchIdAuth = true;
  # Short names of the internal proxy: without a hosts entry, macOS expands `voice`
  # with its search domain and lands on the public wildcard *.marcpartensky.com,
  # hence on the VPS instead of tower (observed on 16/11). /etc/hosts takes
  # precedence over any DNS resolution, hence this marked and idempotent block.
  # The list is DERIVED from modules/intra-hosts.nix (all names served by the
  # proxy) and modules/public-hosts.nix (`jf.marcpartensky.com` is there so as
  # not to depend on the resolver), so adding a name to the proxy is enough.
  system.activationScripts.intraCaHosts.text = ''
    LINE="100.64.0.3 ${intraNames} ${publicNames}"
    if ! /usr/bin/grep -qxF "$LINE" /etc/hosts 2>/dev/null; then
      /usr/bin/sed -i.bak '/hermes-intra-ca/d;/^100\.64\.0\.3 /d' /etc/hosts
      printf '\n# hermes-intra-ca: short names of the internal proxy (tower)\n%s\n' "$LINE" >> /etc/hosts
      /bin/rm -f /etc/hosts.bak
    fi
  '';
}
