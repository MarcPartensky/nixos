{
  pkgs,
  inputs,
  config,
  lib,
  ...
}: {
  imports = [
    inputs.sops.homeManagerModules.sops
    inputs.typer.homeManagerModules.default

    ../../modules/home/claude-commit
    ../../modules/home/jujutsu
    ../../modules/home/ssh
    ../../modules/home/eternal-terminal
    ../../modules/home/zsh
    ../../modules/home/alacritty
    ../../modules/home/kitty
    ../../modules/home/starship
    ../../modules/home/yt-dlp
    ../../modules/home/syncthing
    ../../modules/home/pgcli
    ../../modules/home/python
    # ../../modules/home/librewolf

    ../../modules/home-mac/aerospace
    ../../modules/home-mac/omniwm
    # Menu bar item: Claude 5 h window, DeepSeek and OpenRouter balances, read
    # from tower's usage dashboard (services/usage-dashboard) so no API key
    # lands on the Mac. App (SwiftBar) copied to /Applications by
    # profiles/macos/configuration.nix.
    ../../modules/home-mac/statusbar
    # Supersonic: desktop client for Navidrome on tower (tailnet), Catppuccin.
    ../../modules/home-mac/supersonic
    ../../modules/home-mac/hermes-desktop-plugins
    ../../modules/home-mac/hermes-skins
    ../../modules/home-mac/hermes-connections
    ../../modules/home-mac/winnie
    # Browsers: same configuration as tower (modules/home/librewolf,
    # modules/home/zen-browser), adapted to macOS. Both keep the .app that comes
    # from upstream and only manage the profile (prefs, add-ons, Shorts CSS).
    ../../modules/home-mac/librewolf
    ../../modules/home-mac/zen-browser
    ../../modules/home-mac/clipsync
    # ../../modules/home-mac/autossh

    # Ungoogled-Chromium driven over CDP by Hermes, with marc's Zen prefs
    # ported (policies, addons, Catppuccin theme). It keeps port 9222, so the
    # Mac stays the default browser target of the tunnels and scripts
    # (modules/home-mac/chrome-hermes is now unused, left for reference).
    ../../modules/home/chromium-hermes
    ../../modules/home/orca
  ];

  my.chromiumHermes.enable = true;

  # Orca: `orca` CLI (the .app is copied by profiles/macos).
  my.orca.enable = true;

  # Menu bar: Claude session window, DeepSeek and OpenRouter balances (plugin
  # in modules/home-mac/statusbar, data from tower's usage dashboard).
  my.statusBar.enable = true;

  # LibreWolf: profile + add-ons + Shorts CSS (app from /Applications).
  my.librewolf.enable = true;

  # Clipboard sync with the tower (Wayland) over SSH: pbpaste/pbcopy here,
  # wl-paste/wl-copy there. Mirror of modules/home/clipsync.
  my.clipsyncMac.enable = true;
  # Zen: profile + add-ons + prefs (Zen.app from upstream, no darwin package).
  my.zenBrowser.enable = true;

  home.username = "marc";
  home.homeDirectory = pkgs.lib.mkForce (
    if pkgs.stdenv.isDarwin
    then "/Users/marc"
    else "/home/marc"
  );
  home.stateVersion = "25.11";
  home.packages = with pkgs; [
    fzf
    gemini-cli
    geminicommit
    tree
    eza
    bat
    gnupg
    # claude-code
    # black
    ncdu
    nix-du
    util-linux
    sops
    typer
    # typer-race: terminal client for the rooms of typer.marcpartensky.com,
    # from the typer flake (own repo, git+https://codeberg.org/mazex/typer);
    # ttyper remains the solo exercise.
    (pkgs.callPackage (inputs.typer.outPath + "/package.nix") {})
    ttyper # TUI version of typer.macpartensky.com (typing exercise)
    nerd-fonts.meslo-lg # MesloLGS NF
    nmap
    just
    # Terminal multiplexer for the Windows VM window: one zellij session whose
    # pane is an ssh into the guest (see below).
    zellij
    age
    speedtest-go
    gh
    uv

    # missing neovim deps
    ripgrep # telescope live-grep + vim.health
    fd # telescope extended
    stylua # conform lua formatter
    prettier # conform prettier
    tree-sitter # lspsaga + nvim-treesitter CLI
    sox # gp.nvim audio
    pngpaste # img-clip (macOS)
    findutils # GNU find (fix fzf-lua "illegal option")
    luarocks # lazy.nvim rocks

    neovim-node-client # node provider

    # (nerdfonts.override { fonts = [ "Meslo" ]; })
    # or on recent nixpkgs:
    nerd-fonts.meslo-lg
    meslo-lg
    meslo-lgs-nf
    fastfetch
    htop
    nodejs

    upscayl
    upscayl-ncnn
    realesrgan-ncnn-vulkan
    imagemagick
    wireguard-tools
    iproute2mac
  ];

  programs.typer-race = {
    enable = true;
    url = "ws://100.64.0.4:9146/ws";  # laptop mesh IP
    name = "marc";
    lang = "english200";
    time = 30;
    ui = "en";
  };

  # nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [
  #   "claude-code"
  # ];

  home.sessionVariables = {
    SOPS_AGE_KEY_FILE = "${config.home.homeDirectory}/.config/sops/age/keys.txt";
  };

  # `uv tool install` drops its console scripts in ~/.local/bin (btsh, ruff…).
  # Prepend it so those tools resolve in every shell without an explicit
  # export, and win over an older nix-provided binary of the same name.
  home.sessionPath = ["$HOME/.local/bin"];

  # sops.age.keyFile = "/Users/marc/.config/sops/age/keys.txt";
  sops.age.keyFile = "${config.home.homeDirectory}/.config/sops/age/keys.txt";
  # secrets/mac.yml was orphaned: nothing declared a sops secret out of it
  # (hermes-agent.yml and common.yml already list the mac as a recipient, and
  # its wifi keys duplicated common.yml byte-for-byte). Keeping a default that
  # points at a file nobody reads is how stale copies survive, so the mac now
  # shares the same default as every other host.
  sops.defaultSopsFile = ../../secrets/common.yml;

  # ---------------------------------------------------------------------------
  # Internal tailnet CA: root certificate (sops, cf. profiles/macos)
  # ---------------------------------------------------------------------------
  # The root is PUBLIC material but marc does not want it in the repo: the
  # certificate lives in secrets/intra-ca-certs.yml and is rendered at
  # activation. nix-darwin's security.pki.certificateFiles would need it at
  # BUILD time, so profiles/macos/configuration.nix points SSL_CERT_FILE and
  # NIX_SSL_CERT_FILE at the bundle below, and the keychain install at the
  # single-certificate template. The explicit `path` values are what that file
  # references: do not move them without editing it.
  sops.secrets.intra_ca_root_crt = {
    sopsFile = ../../secrets/intra-ca-certs.yml;
    key = "root_crt";
  };
  sops.templates."intra-ca-root.crt" = {
    path = "${config.home.homeDirectory}/.config/sops-nix/secrets/rendered/intra-ca-root.crt";
    mode = "0444";
    content = config.sops.placeholder.intra_ca_root_crt;
  };
  sops.templates."intra-ca-bundle.crt" = {
    path = "${config.home.homeDirectory}/.config/sops-nix/secrets/rendered/intra-ca-bundle.crt";
    mode = "0444";
    content = ''
      ${builtins.readFile "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"}
      ${config.sops.placeholder.intra_ca_root_crt}
    '';
  };

  services.gpg-agent = {
    enable = true;
    pinentry.package = pkgs.pinentry-curses;
  };

  programs.home-manager = {
    enable = true;
    # backupFileExtension = "backup";
    # backupCommand',
  };

  programs.git = {
    enable = true;
    settings.user.name = "Marc Partensky";
    settings.user.email = "marc@marcpartensky.com";
  };

  # Same jj config as the NixOS hosts (modules/home/jujutsu), identity included:
  # one address everywhere, never a machine-derived one.

  programs.zsh.enable = true;

  # Skins Hermes (pack Hermes Menagerie) -> ~/.hermes/skins/
  my.hermesSkins.enable = true;

  # Desktop connections: drop the ids that survive a deletion in
  # active-profile.json, otherwise the app keeps a `hermes serve` alive on tower
  # for a connection that no longer exists (4 backends measured 07/12/2026).
  my.hermesDesktopConnections.enable = true;


  # Desktop plugin "Claude Code Theme": flat surfaces, grey bubbles
  # right-aligned, composer and panels as rounded cards (the Claude look),
  # with the accent replaced by the Catppuccin mauve: #8839ef (Latte, light mode)
  # and #cba6f7 (Mocha, dark mode).
  #
  # Source pinned to the Hermes catalog revision (the same as
  # `hermes plugins install aliilhami/hermes-claude-code-theme`): it does not move
  # on `nix flake update`, rev + hash are edited together.
  #
  # A single touch-up, in --replace-fail (a plugin update that changes
  # this line breaks the build instead of leaving a ghost setting): the default
  # accent, because the plugin setting lives in the renderer's
  # localStorage and so cannot be pre-filled from Nix.
  #
  # Plus the sidebar, one notch darker than the rest: the theme flattens
  # everything onto --ccl-bg, we define --ccl-sidebar per mode and wire it to
  # --ui-sidebar-surface-background. Hue = that of the accent (mauve), very
  # light, like the Catppuccin themes that tint their surfaces with the
  # flavor color: #1a191e in dark, #f4f2f6 in light. No bluish grey
  # (mantle Mocha #181825 tried and rejected: too blue).
  # WARNING: this variable
  # is shared with the status bar and the title bar of a pane
  # (tree-group.tsx), so the three become a single flat surface, and the
  # chat area banner stays on the base: the step is intended, it is
  # what draws the left column. Do NOT re-tint this variable with
  # the mauve accent: it produces an ugly seam in the middle of the top bar.
  my.hermesDesktopPlugins = {
    enable = true;
    plugins.claude-code-theme = pkgs.runCommand "hermes-claude-code-theme-plugin.js" { } ''
      cp ${pkgs.fetchFromGitHub {
        owner = "aliilhami";
        repo = "hermes-claude-code-theme";
        rev = "d2430687cde455e470f5f75b951e488eb0938e61";
        hash = "sha256-o9MAH3sM6BwqgjROLzrLkxNoZ2lkX36D40ZNNVaDBwM=";
      }}/desktop/plugin.js $out

      substituteInPlace $out --replace-fail \
        "const DEFAULTS = { accentEnabled: false, accentLight: '#2d2d2b', accentDark: '#e7e7e7' }" \
        "const DEFAULTS = { accentEnabled: true, accentLight: '#8839ef', accentDark: '#cba6f7' }"

      substituteInPlace $out --replace-fail \
        "  --ccl-bg: #fbfbf9; --ccl-card: #ffffff; --ccl-subtle: #f7f7f6; --ccl-hover: #f3f3f2;" \
        "  --ccl-bg: #fbfbf9; --ccl-card: #ffffff; --ccl-subtle: #f7f7f6; --ccl-hover: #f3f3f2; --ccl-sidebar: #f4f2f6;"

      substituteInPlace $out --replace-fail \
        "  --ccl-bg: #151515; --ccl-card: #1e1e1e; --ccl-subtle: #232323; --ccl-hover: #2a2a2a;" \
        "  --ccl-bg: #151515; --ccl-card: #1e1e1e; --ccl-subtle: #232323; --ccl-hover: #2a2a2a; --ccl-sidebar: #1a191e;"

      substituteInPlace $out --replace-fail \
        "  --ui-sidebar-surface-background: var(--ccl-bg) !important;" \
        "  --ui-sidebar-surface-background: var(--ccl-sidebar) !important;"

      # Message bubbles and input fields on the same flat surface as the left
      # bar: marc wants fewer different greys in the interface. --ccl-bubble
      # carries its own bubbles, --ccl-card the composer (and, while at it,
      # the dropdown menus and the cards of the files panel, which were at a
      # fourth grey).
      substituteInPlace $out --replace-fail \
        "  --ccl-bubble: #f1f1f0; --ccl-row-active: #eeedeb; --ccl-row-open: #f4f3f1;" \
        "  --ccl-bubble: var(--ccl-sidebar); --ccl-row-active: #eeedeb; --ccl-row-open: #f4f3f1;"

      substituteInPlace $out --replace-fail \
        "  --ccl-bubble: #262626; --ccl-row-active: #303030; --ccl-row-open: #242424;" \
        "  --ccl-bubble: var(--ccl-sidebar); --ccl-row-active: #303030; --ccl-row-open: #242424;"

      substituteInPlace $out --replace-fail \
        "  --composer-fill: var(--ccl-card) !important;" \
        "  --composer-fill: var(--ccl-sidebar) !important;"

      substituteInPlace $out --replace-fail \
        "  background: var(--ccl-card) !important;" \
        "  background: var(--ccl-sidebar) !important;"
    '';
  };

  # Build of the Winnie app on the Mac: winnie-doctor, winnie-sync, winnie-ios,
  # winnie-macos, winnie-front, winnie-verify. The toolchain stays in the
  # devShell of the `winnie` flake, these commands only call it.
  my.winnie.enable = true;

  # `ssh winvm` (Windows test VM of the laptop) is declared in
  # modules/home/ssh: the guest is its own tailnet node, so the alias takes
  # the mesh path (fallback: `winvmjump` through the laptop's loopback).

  # Window on that guest: Alacritty -> zellij session `win` -> ssh winvm. The pane
  # loops, so a dropped link (Mac asleep, guest rebooted) reconnects instead of
  # closing the pane. Launch it with:
  #   alacritty -e zellij attach win || alacritty -e zellij -s win -l winvm
  xdg.configFile."zellij/layouts/winvm.kdl".text = ''
    layout {
        pane command="sh" {
            args "-c" "while :; do ssh winvm; echo '[winvm: link down, retry in 3s]'; sleep 3; done"
        }
    }
  '';

  # Eternal Terminal connections to the NixOS hosts: `et tower` = recorded zellij.
  my.et = {
    enable = true;
    hosts = {
      tower = {};
      towerlocal = {};
    };
  };

  # SSH keys authorized on marc@mac:
  #   - hermes@tower, so the agent (running on tower) can enter marc@ ;
  #   - marc@Air-de-Marc, the Mac's own ed25519 key, so marc can
  #     connect to it from another tailnet machine (ssh marc@100.64.0.5)
  #     and so the `mac` alias answers from the Mac.
  # Idempotent append rather than home.file.".ssh/authorized_keys": NEVER
  # replaces an authorized_keys already in place (the home-manager .bak would lose
  # the existing keys).
  home.activation.addHermesAuthorizedKey = lib.hm.dag.entryAfter ["writeBoundary"] ''
    mkdir -p "$HOME/.ssh"
    chmod 700 "$HOME/.ssh"
    touch "$HOME/.ssh/authorized_keys"
    for key in \
      'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKF3huPUXHP6P6SBXHHw9k7HGh6Cs8ntoRk2pnqrG2Hc hermes@tower' \
      'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMdX5m7b8xWL/9ZUeFRxahB4YY0v2rAV5CCFv8xTOlUh marc@Air-de-Marc'; do
      grep -qxF "$key" "$HOME/.ssh/authorized_keys" || echo "$key" >> "$HOME/.ssh/authorized_keys"
    done
    chmod 600 "$HOME/.ssh/authorized_keys"
  '';

  # SSH: no override here any more. The shared module (modules/home/ssh) points
  # every tailnet alias (tower, deck, laptop, mac, phone, vps) at its mesh
  # address, which works from any network without the rack ProxyJump. The
  # former tower=10.100.0.3 (wg1 via rack, ~85 KB/s) and deck=192.168.1.67
  # (LAN-only) overrides were removed on 2026-11-24.

  # Matrix clients on marc's own homeserver (@marc:matrix.marcpartensky.com).
  # Tesseract reads provisioning.json first (upstream docs/PROVISIONING.md):
  # the homeserver shows as the login field placeholder and the username is
  # prefilled. (nix-darwin's system.defaults only accepts its built-in
  # domains, so the per-user file, which Tesseract checks first, is the
  # declarative source.) Password + device verification stay interactive on
  # first launch: no declarative config can create a proper E2EE device,
  # and a token minted without one cannot decrypt.
  home.file."Library/Application Support/Tesseract/provisioning.json".text = builtins.toJSON {
    default_homeserver = "https://matrix.marcpartensky.com";
    default_username = "marc";
  };

  # Komai: default profile config in its YAML settings (upstream docs
  # recommend home-manager for exactly this). Partial files are completed
  # with defaults on first launch, so only durable non-secret keys belong
  # here. Komai has no default-homeserver setting and writes session.yml
  # only after a real login, so the server is entered once at first login
  # (a full MXID triggers .well-known auto-detection). Path: Qt
  # GenericConfigLocation on macOS is ~/Library/Preferences and Komai
  # appends komai/profiles/<id>/.
  home.file."Library/Preferences/komai/profiles/default/config.yml".text = ''
    meta:
      settings_schema_version: 3
    secrets:
      provider: secret_service
  '';
}
