{pkgs, ...}:
let
  marcbar = import ./package.nix {inherit pkgs;};
in {
  home.packages = [marcbar];

  # Data scripts polled by marcbar (see src/main.rs).
  xdg.configFile."marcbar/fin_status.py".source = ./fin_status.py;
  xdg.configFile."marcbar/usage_status.py".source = ./usage_status.py;
  xdg.configFile."marcbar/weather_status.py".source = ./weather_status.py;

  systemd.user.services.marcbar = {
    Unit = {
      Description = "macOS-style menu bar (finances + AI usage)";
      After = ["graphical-session-pre.target"];
      PartOf = ["graphical-session.target"];
    };
    Service = {
      ExecStart = "${marcbar}/bin/marcbar";
      Restart = "on-failure";
      RestartSec = "3s";
    };
    Install.WantedBy = ["graphical-session.target"];
  };
}
