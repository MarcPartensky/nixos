{ config, lib, pkgs, inputs, ... }:

# datap SERVER on the tablet (shell/HTTP/MCP over sound), the Nix-on-Droid
# counterpart of the tower/deck setup -- but it CANNOT reuse their NixOS
# modules (`services.datap` / `services.btSink`): those pose
# `systemd.user.services`, `hardware.bluetooth` and `security.sudo`, none of
# which exist in a Nix-on-Droid config (unprivileged proot, NO systemd). So
# this module rebuilds the server the Nix-on-Droid way: a plain binary plus a
# `nohup`/pidfile/watchdog launcher, exactly like `phone-up` in
# hermes-access.nix.
#
# SKELETON -- the audio path is NOT wired yet. `datap up` starts and holds the
# link, but on Android the headset's SCO/A2DP stream is owned by the Android
# audio HAL, not by PipeWire+BlueZ (what pw.rs expects) nor by a plain ALSA
# device. Two ways to feed it, to be decided/validated on THIS rooted kernel
# (cf. the conversation that created this file):
#   * voie A -- hand the Bluetooth controller to BlueZ + run PipeWire inside
#     the proot, so `bluez_input/bluez_output` SCO nodes appear (pw.rs path).
#   * voie B -- let Android hold the JBL and expose the SCO/A2DP route as an
#     ALSA PCM (/dev/snd); then set `inputDevice`/`outputDevice` below to that
#     ALSA device so datap's cpal/ALSA backend reads it.
# Until one is wired, leave inputDevice/outputDevice null: the server runs and
# is reachable, it just carries no audio yet.
#
# DEPLOYMENT: datap is a PRIVATE input, so the device's own `just droid` (which
# fetches the PUBLIC github flake) cannot build this. Deploy with `just
# droid-tablet` instead: tower EVALUATES the generation (datap overridden to the
# local clone), the DERIVATION is copied to the tablet, and the tablet realises
# it NATIVELY -- datap's `snow` crate SIGSEGVs under qemu, so tower cannot
# cross-build it. Never over port 22 (SELinux). See the Justfile recipe.

let
  inherit (config.user) home;
  cfg = config.nod-datap;

  stateDir = "${home}/datap";
  pidf = "${stateDir}/datap.pid";
  wdPidf = "${stateDir}/watchdog.pid";
  logf = "${stateDir}/datap.log";

  bin = lib.getExe cfg.package;

  # Audio device selectors go BEFORE the `up` subcommand ("Before the command:
  # --in NAME, --out NAME"); the trusted keys go AFTER it (as in the tower
  # module). Everything is resolved at build time into one argv string.
  audioArgs =
    lib.optionals (cfg.inputDevice != null) [ "--in" cfg.inputDevice ]
    ++ lib.optionals (cfg.outputDevice != null) [ "--out" cfg.outputDevice ];
  trustArgs = lib.concatMap (k: [ "--trust" k ]) cfg.trustedKeys;
  upArgv = lib.escapeShellArgs (audioArgs ++ [ "up" ] ++ trustArgs ++ cfg.extraArgs);

  datapWatchdog = pkgs.writeScriptBin "datap-watchdog" ''
    #!${pkgs.runtimeShell}
    while true; do
      ${pkgs.coreutils}/bin/sleep 120
      /nix/var/nix/profiles/nix-on-droid/nix-on-droid-path/bin/datap-up || true
    done
  '';

  datapUp = pkgs.writeScriptBin "datap-up" ''
    #!${pkgs.runtimeShell}
    core=${pkgs.coreutils}/bin
    $core/mkdir -p ${stateDir}

    alive() {
      [ -f "$1" ] && kill -0 "$($core/cat "$1" 2>/dev/null)" 2>/dev/null
    }

    # Log rotation: the server reconnects in a loop if audio is absent, so the
    # log would grow without bound (same lesson as the tunnel logs).
    if [ -f ${logf} ] && [ "$($core/stat -c %s ${logf} 2>/dev/null || echo 0)" -gt 5000000 ]; then
      $core/tail -c 200000 ${logf} > ${logf}.tmp && $core/mv ${logf}.tmp ${logf}
    fi

    # 1) the server itself
    if alive ${pidf}; then
      :
    else
      $core/rm -f ${pidf}
      # PATH so the remote shell datap opens finds the usual tools.
      export PATH=/nix/var/nix/profiles/nix-on-droid/nix-on-droid-path/bin:$PATH
      $core/nohup ${bin} ${upArgv} >> ${logf} 2>&1 &
      echo $! > ${pidf}
      echo "[datap-up $($core/date 2>/dev/null)] started: datap ${upArgv}" >> ${logf}
    fi

    # 2) watchdog: restarts the server if it dies
    if alive ${wdPidf}; then
      :
    else
      $core/rm -f ${wdPidf}
      $core/nohup ${datapWatchdog}/bin/datap-watchdog >> ${stateDir}/watchdog.log 2>&1 &
      echo $! > ${wdPidf}
    fi
  '';

  datapDown = pkgs.writeScriptBin "datap-down" ''
    #!${pkgs.runtimeShell}
    core=${pkgs.coreutils}/bin
    for p in ${wdPidf} ${pidf}; do
      if [ -f "$p" ]; then
        kill "$($core/cat "$p" 2>/dev/null)" 2>/dev/null || true
        $core/rm -f "$p"
      fi
    done
    echo "datap stopped"
  '';

  datapStatus = pkgs.writeScriptBin "datap-status" ''
    #!${pkgs.runtimeShell}
    core=${pkgs.coreutils}/bin
    check() {
      if [ -f "$2" ] && kill -0 "$($core/cat "$2" 2>/dev/null)" 2>/dev/null; then
        echo "$1: UP (pid $($core/cat "$2"))"
      else
        echo "$1: DOWN"
      fi
    }
    check datap ${pidf}
    check watchdog ${wdPidf}
    echo "== datap status (link) =="
    ${bin} status 2>/dev/null || echo "(server not answering yet)"
    echo "== datap.log (10 last lines) =="
    $core/tail -n 10 ${logf} 2>/dev/null || true
  '';
in
{
  options.nod-datap = {
    enable = lib.mkEnableOption "datap server on this Nix-on-Droid device (tablet)";

    package = lib.mkOption {
      type = lib.types.package;
      default = inputs.datap.packages.${pkgs.stdenv.hostPlatform.system}.default;
      defaultText = lib.literalExpression "inputs.datap.packages.\${system}.default";
      description = ''
        The datap binary (aarch64-linux). `.default` is dynamic (lighter to
        build, its closure is in /nix/store anyway); swap for `.static` if a
        glibc/loader mismatch ever shows up in the proot.
      '';
    };

    trustedKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      # Same controllers as the deck server: run `datap id` on each machine
      # allowed to connect to the tablet and add its key here.
      default = [
        "ce2bb63b9799dcbd9b90f0bb521b6d7ae1199d3a08e3b4a6a5a011730de94c20" # datap id @ tower
        "15bb896133ca200f4bf4bb7d6bf5293f33a7482ffddb98fa3639c07701588172" # datap id @ laptop
      ];
      description = "Public keys (`datap id`) allowed to connect to this server.";
    };

    inputDevice = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "pw";
      description = ''
        `--in` device. null = datap auto-picks. AUDIO IS NOT WIRED YET on the
        tablet: set this once the headset's capture route is reachable (see the
        voie A / voie B note at the top of this file).
      '';
    };

    outputDevice = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "pw";
      description = "`--out` device. null = datap auto-picks. See inputDevice.";
    };

    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "--volume" "1.5" ];
      description = "Extra arguments appended to `datap up`.";
    };

    autostart = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Start the server at each session (hook in the shell rc files), like phone-up.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.packages = [
      cfg.package # `datap` on PATH for manual use (`datap status`, `datap id`, `datap devices`)
      datapUp
      datapDown
      datapStatus
      datapWatchdog
    ];

    # Not `lib.mkIf`: a build.activation value is coerced straight to a string,
    # so a conditional must stay a string (optionalString), not an mkIf set.
    build.activation.datapAutostart = lib.optionalString cfg.autostart ''
      if [ -z "''${DRY_RUN:-}" ]; then
        for f in ${home}/.zprofile ${home}/.zshrc ${home}/.profile ${home}/.bashrc; do
          if ! grep -q nod-datap-autostart "$f" 2>/dev/null; then
            printf '\n# nod-datap-autostart\nif [ -x /nix/var/nix/profiles/nix-on-droid/nix-on-droid-path/bin/datap-up ]; then /nix/var/nix/profiles/nix-on-droid/nix-on-droid-path/bin/datap-up >/dev/null 2>&1 || true; fi\n' >> "$f"
          fi
        done
      fi
    '';
  };
}
