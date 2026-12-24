{pkgs, ...}:
let
  marcbar = import ./package.nix {inherit pkgs;};
in {
  home.packages = [marcbar];

  systemd.user.services.marcbar = {
    Unit = {
      Description = "macOS-style menu bar (weather, clock, battery, hover panels)";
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
