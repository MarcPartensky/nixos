{
  pkgs,
  lib,
  inputs,
  ...
}:
let
  # SDDM looks up themes in `ThemeDir`, which is
  # /run/current-system/sw/share/sddm/themes: the theme package therefore has
  # to land in environment.systemPackages. Putting it only in extraPackages
  # extends the sddm wrapper's Qt paths, not that directory.
  greeterTheme = pkgs.catppuccin-sddm.override {
    flavor = "mocha";
    accent = "lavender";
  };
in {
  # 1. Enable Niri (handles the installation and the session file)
  # The session launched by SDDM must be the SAME build as the one home-manager
  # puts in marc's PATH: 26.04 (pkgs.niri) drops virtual-keyboard keys for its
  # own binds, so a remote session (wayvnc) cannot use the navigation shortcuts.
  # See the niri-unstable pin in flake.nix.
  programs.niri = {
    enable = true;
    package = inputs.niri.packages.${pkgs.stdenv.hostPlatform.system}.niri-unstable;
  };

  # 2. Configure the Display Manager (SDDM)
  services.displayManager = {
    sddm.enable = lib.mkDefault true;
    sddm.wayland.enable = true; # Recommended for Niri (native Wayland)

    # 3. Configure AutoLogin
    autoLogin = {
      enable = true;
      user = "marc";
    };

    # Set the default session to niri
    defaultSession = lib.mkDefault "niri";

    # Theme of the greeter. With a working autologin it is only seen after a
    # logout or when the autologin fails, but the stock theme is the bare
    # default one ("Loaded empty theme configuration" in the journal).
    sddm.theme = "catppuccin-mocha-lavender";
    sddm.extraPackages = [ greeterTheme ];
  };

  environment.systemPackages = [ greeterTheme ];

  # Relogin after the session ends, not only at greeter start. A bare
  # autologin fires once: when a session died without logout (loginctl
  # terminate-user marc by an audio mission, 20/12/2026), tower stayed on
  # the password greeter indefinitely and niri never came back. The
  # generated 00-nixos.conf carries Relogin=false; this later conf.d file
  # wins, so SDDM autologins marc again whatever ended the session.
  environment.etc."sddm.conf.d/zz00-relogin.conf".text = ''
    [Autologin]
    Relogin=true
  '';

  # The autologin goes through the `sddm-autologin` PAM service, which
  # includes `login`. There pam_lastlog2 is `required` (programs/shadow.nix),
  # so a single SQLITE_BUSY on /var/lib/lastlog/lastlog2.db aborts the whole
  # session: on 05/12/2026 the first session right after boot got
  # "SQL error: database is locked" -> "openSession: System error" ->
  # "Authentication error: ERROR_INTERNAL" -> "Session started false", and
  # SDDM fell back to the greeter instead of logging marc in. lastlog only
  # feeds the "Last login: ..." line, nothing here reads it.
  security.pam.services.login.lastlog.enable = lib.mkForce false;
}
