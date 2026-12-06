# services/system-health-guard/default.nix
# Watchdog against slow crash loops.
#
# What it fixes: a service that dies ~20 s after each start never trips
# systemd's start rate limit (DefaultStartLimitIntervalSec=10 s), so
# `Restart=always` keeps restarting it forever and the container churn burns
# CPU and ZFS writes. Measured on 05/12/2026: podman-reactive-resume had been
# restarted 39 times with nothing visible in `systemctl --failed`.
#
# Two jobs, once a minute, as root:
#   1. detect units whose ExecMainStartTimestamp changed >= 5 times in 10 min
#      (catches external starts too, e.g. Sablier, which do not increment
#      NRestarts), and STOP them when they also burn CPU;
#   2. report units that are `failed` (once every 6 h) and units that burn
#      >= 3 cores for 5 minutes in a row.
# Alerts go to the encrypted Matrix room "Hermes" through a wrapper that drops
# to user hermes and runs `hermes send`, the same path as the gotify-matrix
# relay. Gotify lives on the VPS since 20/11/2026 and its former tower token no
# longer authenticates, so Matrix is the channel that reaches the phone.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.system-health-guard;

  # The guard reads YAML; the file is generated here so the thresholds live in
  # Nix (single source of truth) instead of a hand-edited file under /etc.
  yamlScalar = value:
    if builtins.isBool value then
      (if value then "true" else "false")
    else if builtins.isInt value || builtins.isFloat value then
      toString value
    else
      "\"${toString value}\"";
  yamlList = items: "[ " + lib.concatMapStringsSep ", " yamlScalar items + " ]";
  settingsYaml = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (
      key: value: if builtins.isList value then "${key}: ${yamlList value}" else "${key}: ${yamlScalar value}"
    ) cfg.settings
  ) + "\n";

  settingsFile = builtins.toFile "system-health-guard.yaml" settingsYaml;
  python = cfg.pythonPackage;
  hermesBin = "${config.services.hermes-agent.package}/bin/hermes";

  # The guard runs as root (it stops system units) but `hermes send` must run as
  # the hermes user, which owns the Matrix token and the E2EE device. Same
  # recipe as the gotify-matrix relay unit.
  notifyCmd = pkgs.writeShellScript "system-health-guard-notify" ''
    exec ${pkgs.util-linux}/bin/runuser -u hermes -- \
      env HOME=/var/lib/hermes HERMES_HOME=/var/lib/hermes/.hermes \
      ${hermesBin} send --to "matrix:${cfg.matrixRoom}" "$@"
  '';

  defaultSettings = {
    loop_window_s = 600;
    loop_min_starts = 5;
    loop_min_cores = 0.15;
    loop_dedup_s = 1800;
    max_stops_per_unit = 2;
    failed_dedup_s = 21600;
    hot_cores = 3.0;
    hot_ticks = 5;
    hot_dedup_s = 7200;
  };

  neverStop = [
    "^systemd-"
    "^dbus"
    "^user@"
    "^getty"
    "^sshd"
    "^tailscaled"
    "^k3s"
    "^containerd"
    "^postgresql"
    "^hermes"
    "^newt"
    "^pangolin"
    "^sablier"
    "^synapse"
    "^nginx"
    "^gotify"
    "^zitadel"
    "^vaultwarden"
    "^immich-"
    "^nix-"
    "^atticd"
    "^zfs"
    "^network"
    "^firewall"
    "^nixos-"
    "^podman\\.service"
  ];

  hotIgnore = [
    "^nix-"
    "^k3s"
    "^postgresql"
    "^podman"
    "^atticd"
    "^immich-"
    "^beef"
    "^synapse"
    "^windmill"
    "^nixos-"
    "^hermes"
  ];
in
{
  options.services.system-health-guard = {
    enable = lib.mkEnableOption "watchdog that stops crash-looping units and reports them through Gotify";

    interval = lib.mkOption {
      type = lib.types.str;
      default = "60s";
      description = "Delay between two scans (systemd timer cadence).";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/system-health-guard";
      description = "Directory holding state.yaml (per-unit start history, dedup markers).";
    };

    pythonPackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
      defaultText = lib.literalMD "python3 with pyyaml";
      description = "Interpreter used to run the guard (needs pyyaml).";
    };

    settings = lib.mkOption {
      type = lib.types.attrsOf (lib.types.either lib.types.int (lib.types.either lib.types.float (lib.types.listOf lib.types.str)));
      default = defaultSettings;
      description = "Thresholds written to /etc (see guard.py DEFAULTS for the meaning).";
    };

    matrixRoom = lib.mkOption {
      type = lib.types.str;
      default = "!bHIbXBYEcLDiMFtbse:matrix.marcpartensky.com";
      description = "Encrypted Matrix room that receives the alerts (same one as the Gotify bridge).";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.system-health-guard = {
      description = "Stops crash-looping units and reports failed/hot units to Matrix";
      # No Restart=: a timer-driven oneshot. A crash inside the script is caught
      # and reported by the script itself (see main()).
      serviceConfig = {
        Type = "oneshot";
        Nice = 10;
        IOSchedulingClass = "idle";
        CPUQuota = "50%";
        StateDirectory = "system-health-guard";
        StateDirectoryMode = "0750";
        NoNewPrivileges = true;
        ProtectHome = true;
        PrivateTmp = true;
      };
      environment = {
        SHG_NOTIFY_CMD = "${notifyCmd}";
        PYTHONUNBUFFERED = "1";
      };
      script = ''
        exec ${python}/bin/python3 ${./guard.py} \
          --state-dir ${cfg.stateDir} \
          --config ${settingsFile}
      '';
    };

    systemd.timers.system-health-guard = {
      description = "Scan for crash loops every ${cfg.interval} (system-health-guard)";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = cfg.interval;
        Unit = "system-health-guard.service";
      };
    };
  };
}
