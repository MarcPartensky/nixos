{
  pkgs,
  config,
  lib,
  ...
}: let
  autoWallpaper = pkgs.writers.writePython3Bin "auto-wallpaper" {
    libraries = [pkgs.python3Packages.pyyaml];
    flakeIgnore = ["E" "W"];
  } (builtins.readFile ./auto_wallpaper.py);

  # Wallpapers live in marc's own clone of the (private) wallpapers repo: the
  # images are far too big and too private for the nix store, so the module
  # only points at the checkout, it never fetches it.
  wallpaperDir = "${config.home.homeDirectory}/git/wallpapers";

  wallpaperConfig = {
    pool_size = 10;
    wallpaper_dir = wallpaperDir;
    weather_factors = {
      "rain" = 0.7;
      "cloud" = 0.8;
      "overcast" = 0.7;
      "clear" = 1.0;
      "snow" = 0.9;
    };
    awww = {
      transition_type = "fade";
    };
  };
in {
  home.packages = with pkgs; [
    awww
    imagemagick
    curl
    autoWallpaper
  ];

  # The config lives OUTSIDE the git checkout (~/.config, not ~/git/wallpapers):
  # a home-manager file inside the repo showed up as `M config.yml` in
  # `git status` on tower, and it made the checkout impossible to clone back on
  # the laptop (home-manager had created the directory first).
  home.file.".config/wallpapers/config.yml".text = builtins.toJSON wallpaperConfig;

  # --- wallpaper daemon -----------------------------------------------------
  # No ConditionEnvironment=WAYLAND_DISPLAY: it is evaluated once, before the
  # compositor may have exported the variable, and a lost race skips the unit
  # for the whole session.
  # No After=graphical-session.target either: systemd implicitly orders a
  # target AFTER every unit it Wants, so `WantedBy=graphical-session.target`
  # plus `After=graphical-session.target` is an ordering cycle. systemd broke
  # it by DELETING the job of the unit that comes last in the chain
  # ("Job auto-wallpaper.service/start deleted to break ordering cycle",
  # laptop journal 07/12/2026 12:55), so the wallpaper never ran at login.
  systemd.user.services.awww-daemon = {
    Unit = {
      Description = "awww wallpaper daemon";
      PartOf = ["graphical-session.target"];
    };
    Service = {
      ExecStart = "${pkgs.awww}/bin/awww-daemon";
      Restart = "always";
      RestartSec = 3;
      X-RestartIfChanged = false;
    };
    Install = {
      WantedBy = ["graphical-session.target"];
    };
  };

  # --- one-shot: pick and apply a wallpaper ---------------------------------
  systemd.user.services.auto-wallpaper = {
    Unit = {
      Description = "Automated wallpaper changer based on light and weather";
      After = ["awww-daemon.service"];
      Wants = ["awww-daemon.service"];
      PartOf = ["graphical-session.target"];
    };
    Service = {
      Environment = with pkgs; ["PATH=${awww}/bin:${imagemagick}/bin:${curl}/bin:${coreutils}/bin"];
      ExecStart = "${autoWallpaper}/bin/auto-wallpaper";
      Type = "oneshot";
      IOSchedulingClass = "idle";
      X-RestartIfChanged = false;
    };
    Install = {
      WantedBy = ["graphical-session.target"];
    };
  };

  # --- periodic refresh -----------------------------------------------------
  # WantedBy=graphical-session.target, NOT timers.target: timers.target is
  # reached at boot, before any Wayland session exists, so a condition (or the
  # script) there meant the timer never armed. OnActiveSec counts from the
  # session start here.
  systemd.user.timers.auto-wallpaper = {
    Unit = {
      Description = "Timer for auto-wallpaper";
      PartOf = ["graphical-session.target"];
    };
    Timer = {
      OnActiveSec = "2m";
      OnUnitActiveSec = "30m";
      Unit = "auto-wallpaper.service";
    };
    Install = {
      WantedBy = ["graphical-session.target"];
    };
  };
}
