{config, lib, pkgs, ...}: let
  cfg = config.my.walker;
in {
  options.my.walker = {
    # Application launcher on Mod+D (niri bind), replacing `wofi --show drun`.
    # Walker only renders the UI; elephant (Go daemon) holds the provider
    # catalogue in memory, so showing the launcher is a D-Bus call instead
    # of rescanning every .desktop file at each keypress.
    enable = lib.mkEnableOption "Walker + elephant application launcher (Mod+D)";
  };

  config = lib.mkIf cfg.enable {
    home.packages = with pkgs; [
      walker
      elephant
    ];

    systemd.user.services.elephant = {
      Unit = {
        Description = "Elephant provisioner daemon (Walker backend)";
        After = ["graphical-session-pre.target"];
        PartOf = ["graphical-session.target"];
      };
      Service = {
        ExecStart = "${lib.getExe pkgs.elephant}";
        Restart = "on-failure";
        RestartSec = "3s";
      };
      Install.WantedBy = ["graphical-session.target"];
    };

    systemd.user.services.walker = {
      Unit = {
        Description = "Walker application launcher service (Mod+D frontend)";
        After = ["graphical-session-pre.target" "elephant.service"];
        Wants = ["elephant.service"];
        PartOf = ["graphical-session.target"];
      };
      # Warm GTK layer-shell instance kept resident so Mod+D is a show call,
      # not a cold GTK init. The per-press client is plain `walker`.
      Service = {
        ExecStart = "${lib.getExe pkgs.walker} --gapplication-service";
        Restart = "on-failure";
        RestartSec = "3s";
      };
      Install.WantedBy = ["graphical-session.target"];
    };
  };
}
