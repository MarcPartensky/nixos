{
  inputs,
  pkgs,
  ...
}: {
  imports = [
    inputs.nixvim.homeModules.default
    inputs.sops.homeManagerModules.sops
    ../marc/packages.nix

    # CLI, no impact on the session
    ../../modules/home/git
    ../../modules/home/jujutsu
    ../../modules/home/zsh
    ../../modules/home/ssh
    ../../modules/home/starship
    ../../modules/home/neovim
    ../../modules/home/tealdeer
    ../../modules/home/gh
    ../../modules/home/topgrade
    ../../modules/home/rbw
    ../../modules/home/yt-dlp
    ../../modules/home/pgcli
    # ../../modules/home/geminicommit
    ../../modules/home/claude-commit
    ../../modules/home/tewi
    ../../modules/home/ytui-music

    # GUI as a plain package: useful in Desktop Mode, inert in Gaming Mode
    ../../modules/home/kitty
    ../../modules/home/alacritty
    ../../modules/home/mpv
    ../../modules/home/zathura
    ../../modules/home/zen-browser

    # Ungoogled-Chromium driven over CDP by Hermes, with marc's Zen prefs
    # ported (policies, addons, Catppuccin theme). Started on demand:
    # `ssh deck chromium-hermes-ensure`.
    ../../modules/home/chromium-hermes
  ];

  my.chromiumHermes.enable = true;

  programs.direnv = {
    enable = true;
    enableZshIntegration = true;
    nix-direnv.enable = true;
  };

  # deck-specific, has no place in home.nix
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

  home = {
    username = "marc";
    homeDirectory = "/home/marc";
    stateVersion = "25.11";

    sessionVariables = {
      EDITOR = "nvim";
      VISUAL = "nvim";
    };
  };

  programs.home-manager.enable = true;
}
