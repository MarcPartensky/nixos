{ config, lib, pkgs, ... }:

# Keep this Nix-on-Droid device awake for its servers (datap, the relay,
# userspace tailscale) by holding an Android *partial wakelock* via
# `termux-wake-lock`, so the CPU keeps running when the screen goes off and
# long jobs / ssh / the datap link survive. A battery guard protects a tablet
# left on battery: below `batteryFloor` percent AND discharging, the lock is
# released (`termux-wake-unlock`) so the device may finally sleep instead of
# draining flat. Re-checked every `interval` seconds by a nohup watchdog --
# there is no systemd here, so it uses the same pidfile/nohup pattern as
# nod-datap and phone-up.
#
# The app may not read /sys/class/power_supply (SELinux), so the root service
# (root-ssh.nix) writes "<percent> <status>" into ~/power/battery every 5 min.
# Without a fresh value the level is unknown: the lock is then kept.
#
# WHAT THIS DOES NOT DO: it does not set Android's screen-off timeout. That is
# an OS setting that lives OUTSIDE the proot, and this sandbox has no `su`
# (rooted phone or not), so `settings put system screen_off_timeout` is not
# reachable from here. Set the screen timeout once by hand in Android
# (Settings > Display > Screen timeout) if you want a specific value such as 1h.
# The wakelock above is what actually keeps work alive once the screen is off,
# which is the point of asking for "no sleep".

let
  inherit (config.user) home;
  cfg = config.nod-power;

  stateDir = "${home}/power";
  wdPidf = "${stateDir}/watchdog.pid";
  logf = "${stateDir}/power.log";
  batteryf = "${stateDir}/battery";

  # Sets $level (0-100, or "unknown") and $status.
  readBattery = ''
    read_battery() {
      level= status=
      now=$($core/date +%s)
      seen=$($core/stat -c %Y ${batteryf} 2>/dev/null || echo 0)
      [ $((now - seen)) -lt 1200 ] && read -r level status < ${batteryf}
      case "$level" in ""|*[!0-9]*) level=unknown status=unknown ;; esac
    }
  '';

  # Resolved only after activation (same convention as nod-datap): the
  # nix-on-droid system profile holds termux-wake-lock (termux-tools-wake_lock).
  profBin = "/nix/var/nix/profiles/nix-on-droid/nix-on-droid-path/bin";

  powerWatchdog = pkgs.writeScriptBin "power-watchdog" ''
    #!${pkgs.runtimeShell}
    core=${pkgs.coreutils}/bin
    lock=${profBin}/termux-wake-lock
    unlock=${profBin}/termux-wake-unlock
    ${readBattery}
    held=unknown
    while true; do
      read_battery
      if [ "$level" = unknown ] || [ "$status" != Discharging ] || [ "$level" -ge ${toString cfg.batteryFloor} ]; then
        if [ "$held" != yes ]; then
          "$lock" 2>/dev/null && held=yes
          echo "[$($core/date 2>/dev/null)] wake-lock (batt $level% $status)" >> ${logf}
        fi
      else
        if [ "$held" != no ]; then
          "$unlock" 2>/dev/null && held=no
          echo "[$($core/date 2>/dev/null)] wake-unlock (batt $level% < ${toString cfg.batteryFloor}%, discharging)" >> ${logf}
        fi
      fi
      $core/sleep ${toString cfg.interval}
    done
  '';

  powerUp = pkgs.writeScriptBin "power-up" ''
    #!${pkgs.runtimeShell}
    core=${pkgs.coreutils}/bin
    $core/mkdir -p ${stateDir}

    # The watchdog of this very generation: an older one is replaced below.
    alive() {
      [ -f "$1" ] && $core/tr '\0' ' ' < "/proc/$($core/cat "$1")/cmdline" 2>/dev/null \
        | ${pkgs.gnugrep}/bin/grep -qF ${powerWatchdog}
    }
    # Made here, by the app, so that it carries a label the app can read.
    [ -f ${batteryf} ] || : > ${batteryf}

    if [ -f ${logf} ] && [ "$($core/stat -c %s ${logf} 2>/dev/null || echo 0)" -gt 1000000 ]; then
      $core/tail -c 100000 ${logf} > ${logf}.tmp && $core/mv ${logf}.tmp ${logf}
    fi

    if alive ${wdPidf}; then
      :
    else
      old=$($core/cat ${wdPidf} 2>/dev/null)
      if [ -n "$old" ] && $core/tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null | ${pkgs.gnugrep}/bin/grep -q power-watchdog; then
        kill "$old"
      fi
      $core/rm -f ${wdPidf}
      $core/nohup ${powerWatchdog}/bin/power-watchdog >> ${logf} 2>&1 &
      echo $! > ${wdPidf}
    fi
  '';

  powerDown = pkgs.writeScriptBin "power-down" ''
    #!${pkgs.runtimeShell}
    core=${pkgs.coreutils}/bin
    if [ -f ${wdPidf} ]; then
      kill "$($core/cat ${wdPidf} 2>/dev/null)" 2>/dev/null || true
      $core/rm -f ${wdPidf}
    fi
    ${profBin}/termux-wake-unlock 2>/dev/null || true
    echo "power watchdog stopped, wakelock released"
  '';

  powerStatus = pkgs.writeScriptBin "power-status" ''
    #!${pkgs.runtimeShell}
    core=${pkgs.coreutils}/bin
    ${readBattery}
    if [ -f ${wdPidf} ] && kill -0 "$($core/cat ${wdPidf} 2>/dev/null)" 2>/dev/null; then
      echo "power-watchdog: UP (pid $($core/cat ${wdPidf}))"
    else
      echo "power-watchdog: DOWN"
    fi
    read_battery
    echo "battery: $level% $status (floor ${toString cfg.batteryFloor}%)"
    $core/tail -n 5 ${logf} 2>/dev/null || true
  '';
in
{
  options.nod-power = {
    enable = lib.mkEnableOption "hold an Android wakelock (termux-wake-lock) with a battery guard";

    batteryFloor = lib.mkOption {
      type = lib.types.ints.between 0 100;
      default = 20;
      description = ''
        Below this battery percent AND while discharging, release the wakelock
        so the device may sleep instead of draining flat. While charging the
        lock is always held.
      '';
    };

    interval = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
      description = "Seconds between battery re-checks by the watchdog.";
    };

    autostart = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Start power-up at each session (shell rc hook), like nod-datap and phone-up.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.packages = [ powerUp powerDown powerStatus powerWatchdog ];

    # Not `lib.mkIf`: a build.activation value is coerced straight to a string,
    # so a conditional must stay a string (optionalString), not an mkIf set.
    build.activation.powerAutostart = lib.optionalString cfg.autostart ''
      if [ -z "''${DRY_RUN:-}" ]; then
        for f in ${home}/.zprofile ${home}/.zshrc ${home}/.profile ${home}/.bashrc; do
          if ! grep -q nod-power-autostart "$f" 2>/dev/null; then
            printf '\n# nod-power-autostart\nif [ -x ${profBin}/power-up ]; then ${profBin}/power-up >/dev/null 2>&1 || true; fi\n' >> "$f"
          fi
        done
      fi
    '';
  };
}
