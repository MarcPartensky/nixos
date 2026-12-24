{
  pkgs,
  lib,
  inputs,
  ...
}: let
  # herdr: not yet in nixos-26.05, present in unstable (0.9.0)
  herdrPkg = (import inputs.unstable {system = pkgs.stdenv.hostPlatform.system;}).herdr;

  # electron-mail: nixpkgs 26.05 ships 5.3.8, older than the 5.3.11
  # release (16/12/2026) that fixes the Dec 15 "Something went wrong"
  # Proton WebClient breakage. Full copy of the nixpkgs package with
  # bumped src: overrideAttrs cannot work, wrapType2 derives its
  # extraction from the original src pname/version.
  electronMailPkg = pkgs.appimageTools.wrapType2 {
    pname = "electron-mail";
    version = "5.3.11";
    src = pkgs.fetchurl {
      url = "https://github.com/vladimiry/ElectronMail/releases/download/v5.3.11/electron-mail-5.3.11-linux-x86_64.AppImage";
      hash = "sha256-A4yao3dL7eFwHF+h3M0hFXkAjvNCG/Aw11OofmgvV8U=";
    };
    meta = {
      description = "Unofficial Electron-based ProtonMail desktop client";
      mainProgram = "electron-mail";
      homepage = "https://github.com/vladimiry/ElectronMail";
      license = lib.licenses.gpl3;
      maintainers = with lib.maintainers; [ princemachiavelli BatteredBunny ];
      platforms = [ "x86_64-linux" ];
      changelog = "https://github.com/vladimiry/ElectronMail/releases/tag/v5.3.11";
    };
    extraPkgs = ps: [ ps.libsecret ps.libappindicator-gtk3 ];
  };

  pythonEnv =
    (pkgs.python313.override {
      packageOverrides = self: super: {
        weasel = super.weasel.overridePythonAttrs (old: {
          dontCheckRuntimeDeps = true;
        });
      };
    }).withPackages (ps:
      with ps; [
        numpy
        pandas
        matplotlib
        scipy
        scikit-learn
        ipython
        requests
        pillow
        playwright
        jupyterlab
        edge-tts
      ]);
in {
  home.packages = with pkgs; [
    pythonEnv
    herdrPkg
    bat
    eza
    btop
    ripgrep
    fd
    jq
    tmux
    zellij
    uv
    nmap
    pandoc
    ffmpeg
    imagemagick
    alejandra
    stylua
    yamlfmt
    opentofu
    tree-sitter
    unzip
    cmake
    nodejs
    black
    isort
    gcc
    yt-dlp
    spotdl
    bitwarden-cli
    typer
    # ttyper: touch-typing practice in the terminal (Rust/ratatui),
    # TUI version of typer.macpartensky.com. Lists english200/french200/rust...
    ttyper
    yazi
    eternal-terminal
    # Anki + MCP addon, both from the upstream nixpkgs (see flake.nix)
    inputs.anki-mcp.packages.${pkgs.stdenv.hostPlatform.system}.default
    libreoffice-fresh
    pw-volume
    brightnessctl
    pwvucontrol
    wl-clipboard-rs
    wev
    cliphist
    playerctl
    # Notification daemon binary: swaync (services.swaync module),
    # mako removed 22/12/2026 (no animation, no history).
    udiskie
    glib
    dconf
    libgtop
    libGL
    wireguard-tools
    power-profiles-daemon
    upower
    tlp
    nix-du
    disko
    steam-run
    compose2nix
    helm
    talosctl
    nerdctl
    tmate
    wstunnel
    moodle-dl
    librespeed-cli
    openai-whisper
    gemini-cli
    gemini-cli-bin
    geminicommit
    img2pdf
    poppler-utils
    ffmpegthumbnailer
    texlive.combined.scheme-small
    pandoc-katex
    gurk-rs
    chatgpt-cli
    lowfi
    ytmdl
    ytermusic
    ytui-music
    libsecret
    gnome-online-accounts
    evolution-data-server
    gcr
    libgdata
    gnome-control-center
    firefoxpwa
    mpv
    wpaperd
    wofi
    rofi
    wdisplays
    wayvnc
    # blueberry
    blueman
    grim
    slurp
    swappy
    satty
    electronMailPkg
    grimblast
    nwg-dock-hyprland
    nwg-drawer
    obs-studio
    nuclear
    novnc
    geary
    ytmdesktop
    pipe-viewer
    freetube
    wofi-power-menu
    jellyfin
    gcr_4
    glib-networking
    xdg-desktop-portal-gnome
    gnome-online-accounts-gtk
    versatiles
    gnome-maps
    protonmail-bridge
    pywalfox-native
    wasabiwallet
    mnemosyne
    libheif
    virt-manager
    flatpak
    gnome-software
    code-cursor
    # claude-code: the laptop gets it from the system profile (pinned
    # sadjow build, modules/claude-code-confine.nix, so the nixpkgs one
    # here would only shadow it and drop the confinement keys).
    nautilus
    # Finder-like file manager: places sidebar, breadcrumb, tabs, split view,
    # and Quick Look on space (nemo-preview). nemo-seahorse adds the GPG
    # actions. GTK look comes from modules/home/gtk (Catppuccin Mocha
    # lavender), so both nemo and nautilus follow the theme.
    (nemo-with-extensions.override {
      extensions = [nemo-preview nemo-seahorse];
    })
    firefox
    crosspipe
    gtk3
    gtk4
    onionshare
    # harmonoid
    feishin
    beekeeper-studio
    dbgate
    antares
    pgweb
    zettlr
    pdfarranger
    rqbit
    memorado
    joplin-desktop
    ncspot
    spotify-player
    invidious
    # discord
    signal-desktop
    libratbag
    solaar
    teams-for-linux
    wireguard-ui
    wg-netmanager
    openvpn
    openvpn3
    proton-vpn
    tor-browser
    ungoogled-chromium
    netsurf-browser
    bitwarden-desktop
    # prismlauncher + jre: installed by modules/home/prism-launcher
    # (my.prismLauncher), which also seeds the 1.21.11 instance.
    feh
    # ventoy-full
    zenity
    mesa-demos
    vulkan-tools
    # jre: installed by modules/home/prism-launcher (pinned Java for Prism)
    playwright
    fjo
    sops
    upscayl
    upscayl-ncnn
    realesrgan-ncnn-vulkan
    imagemagick
    lm_sensors
    rqbit
    qbittorrent
  ];

  nixpkgs.config.allowUnfreePredicate = pkg:
    builtins.elem (lib.getName pkg) [
      "claude-code"
      "spotify"
      "cursor" # code-cursor installs lib.getName "cursor"
      # "harmonoid"
      "steam-run"
      "steam-unwrapped"
      "ventoy-gtk3"
      "ventoy"
      # "discord"
    ];

  nixpkgs.config.permittedInsecurePackages = [
    "beekeeper-studio-5.3.4"
    "libsoup-2.74.3"
    "ventoy-gtk3-1.1.10"
    "ventoy-1.1.10"
  ];
}
