{
  inputs,
  pkgs,
  lib,
  config,
  # Which host this home is deployed on (flake.nix homeConfigurations): the
  # agent browser is enabled on the laptop, not on tower.
  hostName ? "tower",
  ...
}: {
  imports = [
    ./packages.nix

    inputs.catppuccin.homeModules.catppuccin
    inputs.nixvim.homeModules.default
    inputs.sops.homeManagerModules.sops
    inputs.sopswarden.homeManagerModules.default
    inputs.niri.homeModules.niri
    inputs.nix-flatpak.homeManagerModules.nix-flatpak
    inputs.spicetify.homeManagerModules.spicetify

    # inputs.backtest.packages.${pkgs.system}.default
    # inputs.option-pricer.packages.${pkgs.system}.default

    ../../modules/home/git
    ../../modules/home/jujutsu
    ../../modules/home/zsh
    ../../modules/home/ssh
    ../../modules/home/eternal-terminal
    ../../modules/home/zellij
    ../../modules/home/tealdeer
    ../../modules/home/neovim
    ../../modules/home/gh
    ../../modules/home/starship
    ../../modules/home/topgrade
    ../../modules/home/rbw
    ../../modules/home/yt-dlp
    ../../modules/home/claude-commit
    ../../modules/home/niri
    ../../modules/home/wayvnc
    ../../modules/home/alacritty
    ../../modules/home/kitty
    # btop: Catppuccin Mocha theme (lavender accent) + CPU view per process.
    # htop (below, xdg.configFile) inherits kitty's ANSI palette; btop
    # is the only one to read a real 24-bit theme file.
    ../../modules/home/btop
    ../../modules/home/wallpapers
    ../../modules/home/syncthing
    ../../modules/home/clipsync
    ../../modules/home/gtk
    ../../modules/home/xdg
    ../../modules/home/satty
    ../../modules/home/pgcli
    ../../modules/home/gpg
    ../../modules/home/wofi
    ../../modules/home/walker
    ../../modules/home/dconf
    ../../modules/home/marcbar
    ../../modules/home/swaync
    ../../modules/home/gammastep
    ../../modules/home/udiskie
    ../../modules/home/kodi
    ../../modules/home/mpv
    ../../modules/home/zen-browser
    ../../modules/home/supersonic
    ../../modules/home/feishin
    # Prism Launcher (Minecraft 1.21.11): seeded instance + Java path kept
    # on the pinned jre across nixpkgs updates (modules/home/prism-launcher).
    ../../modules/home/prism-launcher

    # Applications on tower's niri session: the Electron shell of Hermes and the
    # thClaws window on its served instance. Enabled by hostName below.
    ../../modules/home/hermes-desktop
    ../../modules/home/thclaws
    ../../modules/home/orca
    # Thunderbird (Stalwart mail): enabled on the laptop only below.
    ../../modules/home/thunderbird

    # Ungoogled-Chromium driven over CDP by Hermes (the Zen prefs ported:
    # policies, addons, Catppuccin theme). Enabled on the laptop only, cf
    # `hostName` above; tower keeps its Kasm browser untouched.
    ../../modules/home/chromium-hermes
    ../../modules/home/tor-browser
    # ../../modules/home/nxbt
    ../../modules/home/batsignal
    ../../modules/home/playsched
    ../../modules/home/zathura
    ../../modules/home/spicetify
    ../../modules/home/watt-monitor
    ../../modules/home/deepfilter
    ../../modules/home/tewi
    ../../modules/home/ytui-music
    ../../modules/home/ytm-player
    ../../modules/home/yututui
    ../../modules/home/yt-collate
    ../../modules/home/youtube-music-cli
    ../../modules/home/geminicommit

    ../../modules/home/backtest
    ../../modules/home/portfolio-optimizer
    ../../modules/home/option-pricer
  ];

  my.chromiumHermes.enable = hostName != "tower";

  # Supersonic (Navidrome/Octo client, same as on the Mac): laptop only, the
  # tower home has no desktop session to play music in. The module seeds the
  # config once (Octo on tower:5274, user aonsoku) and the Hermes theme.
  my.supersonic.enable = hostName == "laptop";

  # Feishin, tower's desktop client for the same server. The password is asked
  # once at first launch; nothing secret is declared.
  my.feishin.enable = hostName == "tower";

  # Prism Launcher: same seed on every host (tower has the desktop session),
  # instance 1.21.11, 8 Gio. The Minecraft account stays interactive:
  # accounts.json is never seeded or rewritten.
  my.prismLauncher.enable = true;

  # Hermes Desktop (Electron shell) and thClaws (WebKitGTK window on its served
  # instance) as applications of the desktop session. Both render the shared
  # agent rather than a second copy of it: cf. the module headers.
  # The Electron window is the heaviest idle consumer of tower's cores (57 % of
  # one core for a chat UI), so it is enabled on the laptop too: tower keeps the
  # app installed for now, the laptop is where it is meant to run.
  my.hermesDesktop.enable = builtins.elem hostName ["tower" "laptop"];
  # The laptop desktop is a fresh install: its registry is correct but it has
  # no signed-in session (the "not signed in" loop of 20/12/2026), so its
  # activation mints the native basic-provider sign-in declaratively
  # (modules/home/hermes-desktop, `seedGatewaySession`). Tower and the Mac
  # keep their interactive sessions untouched.
  my.hermesDesktop.seedGatewaySession = hostName == "laptop";
  my.thclawsDesktop.enable = hostName == "tower";

  # Orca (parallel coding agents in git worktrees): tower and laptop.
  my.orca.enable = true;

  # Thunderbird on the laptop desktop: Stalwart account marc@ (IMAP/SMTP on
  # mail.vps.marcpartensky.com), Catppuccin Mocha theme. The password is
  # asked once at first launch; nothing secret is declared.
  my.thunderbird.enable = hostName == "laptop";

  # Walker + elephant daemon launcher on Mod+D (niri bind), replacing wofi.
  # Enabled wherever the niri home module runs; wofi stays installed as a
  # fallback (wofi-power-menu and the old bind are kept for rollback).
  my.walker.enable = hostName != "macos";

  # Clipboard sync with the Mac over SSH (pbcopy/pbpaste, no Mac-side agent).
  my.clipsync.enable = hostName != "macos";

  nixpkgs.config.electron.commandLineArgs =
    "--ozone-platform-hint=auto "
    + "--ozone-platform=wayland "
    + "--disable-gpu-sandbox "
    + "--no-sandbox "
    + "--enable-features=WaylandWindowDecorations";

  sops.age.keyFile = "/home/marc/.config/sops/age/keys.txt";
  sops.defaultSopsFile = lib.mkForce ../../secrets/tower.yml;

  home = {
    username = "marc";
    homeDirectory = "/home/marc";
  };

  # Locally built tools live in ~/.local/bin (datap wrapper, uv tools):
  # same sessionPath as the Mac home (users/mac/home.nix), so plain
  # `datap` resolves in every shell without a manual PATH export.
  home.sessionPath = ["$HOME/.local/bin"];

  home.sessionVariables = {
    EDITOR = "nvim";
    VISUAL = "nvim";
    # hermes sessions launched by marc (herdr panes): share the service
    # state instead of /home/marc/.hermes. This is what makes the herdr
    # integration usable: hermes then runs under marc, the same user as the
    # herdr server, so HERDR_ENV/HERDR_PANE_ID survive and the socket
    # ~/.config/herdr/herdr.sock is accessible.
    # Access to the state dir: hermes group (users.nix) + ACLs declared in
    # profiles/tower/configuration.nix.
    HERMES_HOME = "/var/lib/hermes/.hermes";
    GSETTINGS_SCHEMA_DIR = "${pkgs.gsettings-desktop-schemas}/share/gsettings-schemas/${pkgs.gsettings-desktop-schemas.name}";
    DEFAULT_BROWSER = "${inputs.zen-browser.packages.${pkgs.stdenv.hostPlatform.system}.default}/bin/zen";
    BROWSER = "${inputs.zen-browser.packages.${pkgs.stdenv.hostPlatform.system}.default}/bin/zen";
    ELECTRON_OZONE_PLATFORM_HINT = "wayland";
    NIXOS_OZONE_WL = "1";
    GTK_USE_PORTAL = "1";
    GDK_BACKEND = "wayland";
    XDG_SESSION_TYPE = "wayland";
    QT_QPA_PLATFORM = "wayland";
  };

  # Hermes Desktop window (tower only): its connection registry is edited by
  # modules/home/hermes-desktop (option `my.hermesDesktop.gatewayUrl`), which
  # keeps the one gateway above as the registry's primary connection.

  xdg.enable = true;
  xdg.mimeApps = {
    enable = true;
    defaultApplications = {
      "text/html" = ["zen.desktop"];
      "x-scheme-handler/http" = ["zen.desktop"];
      "x-scheme-handler/https" = ["zen.desktop"];
      "x-scheme-handler/about" = ["zen.desktop"];
      "x-scheme-handler/unknown" = ["zen.desktop"];
      "video/mp4" = ["mpv.desktop"];
    };
  };

  xdg.systemDirs.data = [
    "/var/lib/flatpak/exports/share"
    "/home/marc/.local/share/flatpak/exports/share"
    "/run/current-system/sw/share"
    "/nix/var/nix/profiles/default/share"
    "/etc/profiles/per-user/marc/share"
    "/home/marc/.local/state/nix/profile/share"
    "/nix/profile/share"
    "/home/marc/.nix-profile/share"
  ];

  services.darkman = {
    enable = true;
    settings = {
      lat = 48.8;
      lng = 2.3;
    };
  };

  services.gnome-keyring = {
    enable = true;
    components = ["secrets" "ssh"];
  };

  # Eternal Terminal connections: `et <host>` = zellij + asciinema recording
  # (functions ettower / ettowerlocal / ets generated, cf. modules/home/eternal-terminal)
  my.et = {
    enable = true;
    hosts = {
      tower = { };
      towerlocal = { };
    };
  };

  # zellij stays installed and configured for explicit use (`zellij`,
  # `et-session`), but interactive shells no longer auto-attach to it.
  my.zellij.autostart = false;

  programs.direnv = {
    enable = true;
    enableZshIntegration = true;
    nix-direnv.enable = true;
  };

  home.file."Desktop/return-to-gaming-mode.desktop" = {
    executable = true;
    text = ''
      [Desktop Entry]
      Name=Return to Gaming Mode
      Exec=steamos-session-select gamescope
      Icon=steam
      Terminal=false
      Type=Application
    '';
  };

  # .gtkrc-2.0 is generated by gtk.enable; the old file is not a link
  # to the store, so without force = true activation fails on checkLinkTargets.
  home.file.${config.gtk.gtk2.configLocation}.force = lib.mkForce true;
  xdg.configFile = {
    "gtk-3.0/settings.ini".force = true;
    "gtk-4.0/settings.ini".force = true;
    "gtk-4.0/gtk.css".force = true;
    # htop columns and screens, as close as possible to glances: a row of gauges
    # (CPU + per thread, MEM, SWP, network, disk, load, tasks, uptime, time)
    # then a glances-style process table (CPU%, MEM%, VIRT, RES, PID, USER,
    # NI, S, TIME+, Command). Same file as the system default /etc/htoprc,
    # to avoid depending on whether a personal htoprc exists.
    # force = true replaces a hand-edited htoprc; the link points into the
    # store, so htop can no longer write to it: go through this file.
    "htop/htoprc" = {
      source = ../../modules/nixos/htop/htoprc;
      force = true;
    };
  };

  # systemd keeps a unit in the failed state until it is explicitly reset, even
  # after a later reload gives it a Condition* that no longer matches: the start
  # is then skipped at every activation, but the session stays "degraded" and
  # sd-switch reprints the stale failures on every switch. The units that hit
  # this here (hermes-voice, watt-monitor) are condition-gated and can never
  # run in marc's session (ConditionUser=hermes, needs a battery), so a failed
  # state in this session is always a leftover from before the condition
  # existed.
  # Only units whose conditions are currently unmet are reset: a genuine
  # failure (conditions met, Result=exit-code) is never hidden. Runs before
  # reloadSystemd so the switch output is clean.
  home.activation.resetStaleConditionFailures = lib.hm.dag.entryBefore ["reloadSystemd"] ''
    # The activation PATH carries no systemd, and XDG_RUNTIME_DIR is unset when
    # the activation is driven by the NixOS module: same preamble as
    # reloadSystemd, which is what lets systemctl --user reach the user manager.
    if [[ -d "''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" ]]; then
      hmSystemctl="env XDG_RUNTIME_DIR=''${XDG_RUNTIME_DIR:-/run/user/$(id -u)} PATH=${lib.dirOf config.systemd.user.systemctlPath}:$PATH systemctl"
      while read -r first _; do
        unit="''${first#●}"
        [[ -n "$unit" ]] || continue
        if [[ "$($hmSystemctl --user show --property=ConditionResult --value "$unit" 2>/dev/null || true)" == "no" ]]; then
          verboseEcho "Resetting the stale failed state of $unit (conditions unmet)"
          $hmSystemctl --user reset-failed "$unit" || true
        fi
      done < <($hmSystemctl --user list-units --state=failed --no-legend --plain --no-pager 2>/dev/null || true)
    fi
  '';

  programs.home-manager.enable = true;

  home.stateVersion = "25.11";
}
