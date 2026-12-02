{
  config,
  pkgs,
  lib,
  ...
}: let
  watt-monitor = pkgs.rustPlatform.buildRustPackage rec {
    pname = "watt-monitor";
    version = "main";
    src = pkgs.fetchFromGitHub {
      owner = "jookwang-park";
      repo = "watt-monitor-rs";
      rev = "main";
      hash = "sha256-4xK3v7OvP4eybKraH4mrANlDLNrB1N75g8xkGPeffm8=";
    };
    cargoHash = "sha256-6WAsvlJ4NcOyWBTbcFeMFLLbG5RqBd5wMu6s1GyglBI=";
  };
in {
  home.packages = [watt-monitor];

  # Battery-only tool: on a machine without a battery (tower is a desktop)
  # systemd skips the unit through the condition instead of failing it. The
  # condition is deliberately checked at RUNTIME: builtins.pathExists on /sys
  # returns false in pure eval mode, so an eval-time guard silently installs
  # nothing anywhere and never cleans up a previously installed unit.
  systemd.user.services.watt-monitor = {
    Unit = {
      Description = "Watt Monitor - battery data collector daemon";
      ConditionPathExistsGlob = "/sys/class/power_supply/BAT*";
    };
    Service = {
      Type = "simple";
      # `daemon` is the logger subcommand. Without it the binary starts the TUI,
      # which panics in a service (no TTY), and the old `|| watt-monitor`
      # fallback turned that into a restart loop.
      ExecStart = "${watt-monitor}/bin/watt-monitor daemon";
      Restart = "on-failure";
      RestartSec = 5;
      MemoryMax = "50M";
      CPUQuota = "5%";
    };
    Install.WantedBy = ["default.target"];
  };

  # The upstream Makefile installs its unit as a plain file in
  # ~/.config/systemd/user/, which home-manager refuses to replace (it skips
  # files already in the way). Drop that leftover so the managed unit takes over.
  home.activation.removeLegacyWattMonitorUnit = lib.hm.dag.entryBefore ["checkLinkTargets"] ''
    unit="$HOME/.config/systemd/user/watt-monitor.service"
    if [ -f "$unit" ] && [ ! -L "$unit" ]; then
      verboseEcho "Removing the hand-installed watt-monitor unit"
      run rm -f "$unit"
    fi
  '';
}
