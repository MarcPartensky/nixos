# Declared CONTENT of the Windows guest: what used to be typed by hand, once.
#
# The qcow2 is opaque to Nix, so "declarative" here means one rendered PowerShell
# script (./provision.ps1, idempotent) plus the commands that apply it:
#
#   winvm-provision   push the declared state into the running guest over ssh.
#                     It asserts rather than creates: autologin, the admin
#                     password, the OpenSSH server + sshd_config, the authorized
#                     keys, the firewall rules, no sleep, the clock. Re-running
#                     is the repair path, and a systemd timer re-applies it every
#                     `guest.interval`, so a manual poke inside Windows (a closed
#                     autologin key, a deleted authorized_keys, a firewall turned
#                     off) is corrected without anyone noticing. The admin
#                     password is read from `guest.adminPasswordFile` at run time
#                     and fed on stdin: it never enters the nix store.
#   winvm-seed        render autounattend.xml + provision.ps1 into the HERMESCFG
#                     ISO carried by the install media. That is the reinstall
#                     path: the guest's first logon runs the SAME script, so a
#                     fresh Windows lands on the declared state with no command
#                     typed by hand.
#
# The machine description (disk, RAM, ports, USB radio) stays in ./default.nix.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.winvm;
  g = cfg.guest;

  body = builtins.readFile ./provision.ps1;

  # Everything the script needs to know, injected at its `# @@DECLARED@@` marker.
  # No `$` or backslash escaping here: Nix indented strings keep both literally.
  declaredValues = ''
    $User = "${g.user}"
    $Port = ${toString cfg.sshPort}
    $RdpPort = ${toString cfg.rdpPort}
    $OpenSshUrl = "${g.openSshZipUrl}"
    $PythonUrl = "${lib.optionalString g.python g.pythonInstallerUrl}"
    $ZellijUrl = "${lib.optionalString g.zellij g.zellijZipUrl}"
    $TailscaleMsiUrl = "${lib.optionalString g.tailscale g.tailscaleMsiUrl}"
    $TailscaleLoginUrl = "${g.tailscaleLoginUrl}"
    $InstallDir = "C:\OpenSSH-Win64"
    $SshConfig = "C:\ProgramData\ssh\sshd_config"
    $KeysDir = "C:\ProgramData\ssh\keys"
    $UserHome = Join-Path "C:\Users" $User
    $MarkerDir = "C:\ProgramData\hermes"
    $Marker = Join-Path $MarkerDir "provision.json"
    $RestartFlag = Join-Path $MarkerDir "sshd-restart-needed"
    $ShellUser = "${g.shellUser}"
    $DeclaredKeys = @(
      ${lib.concatMapStringsSep "\n    " (k: ''"${k}"'') g.authorizedKeys}
    )
    $ShellUserKeys = @(
      ${lib.concatMapStringsSep "\n    " (k: ''"${k}"'') g.shellUserKeys}
    )
  '';

  # The generation is a hash of the declaration, so the guest's marker file says
  # which revision of this module it conforms to.
  generation = builtins.substring 0 12 (builtins.hashString "sha256" (declaredValues + body));

  generationLine = ''
    $Generation = "${generation}"
  '';

  declaredScript = pkgs.writeText "winvm-provision.ps1" (
    lib.replaceStrings ["# @@WINVM-DECLARED@@"] [(declaredValues + generationLine)] body
  );

  readPassword = ''
    if [ ! -r "${g.adminPasswordFile}" ]; then
      echo "winvm-provision: cannot read ${g.adminPasswordFile}" >&2
      exit 1
    fi
  '';

  sshOpts = ''
    known_hosts="$HOME/.ssh/winvm_known_hosts"
    mkdir -p "$HOME/.ssh"
    # ConnectTimeout only bounds the TCP connect: a guest whose sshd accepts and
    # then withholds its banner leaves ssh blocked in the handshake forever, and
    # the whole provisioning run hangs with it. Bound every call explicitly.
    # WINVM_SSH_TIMEOUT exists because the provisioning pass legitimately runs for
    # a minute (installs, ACL sweeps); everything else must fail fast instead of
    # hanging on a guest that accepts the connection and never answers.
    run_ssh() {
      "${pkgs.coreutils}/bin/timeout" "''${WINVM_SSH_TIMEOUT:-30}" ssh -o BatchMode=yes -o ConnectTimeout=3 -o LogLevel=ERROR \
        -o StrictHostKeyChecking=accept-new \
        -o UserKnownHostsFile="$known_hosts" \
        -p "${toString cfg.sshPort}" "${g.user}@127.0.0.1" "$@"
    }
    # The payload goes over scp rather than stdin: see bootstrap.ps1 for why a
    # Windows sshd can leave the guest waiting for EOF that never comes.
    put_file() {
      "${pkgs.coreutils}/bin/timeout" 120 scp -o BatchMode=yes -o ConnectTimeout=3 -o LogLevel=ERROR -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$known_hosts" -P "${toString cfg.sshPort}" "$1" "${g.user}@127.0.0.1:$2"
    }

    probe() {
      "${pkgs.coreutils}/bin/timeout" 6 ssh -o BatchMode=yes -o ConnectTimeout=2 -o LogLevel=ERROR \
        -o StrictHostKeyChecking=accept-new \
        -o UserKnownHostsFile="$known_hosts" \
        -p "${toString cfg.sshPort}" "${g.user}@127.0.0.1" "exit 0" >/dev/null 2>&1
    }
  '';

  provision = pkgs.writeShellScriptBin "winvm-provision" ''
    set -eu
    ${sshOpts}

    usage() {
      cat <<'EOF'
    winvm-provision - apply the declared Windows guest state (services.winvm.guest)

    usage: winvm-provision [--wait SECONDS] [--if-up]

      --wait S   retry the connection for up to S seconds (a booting VM needs ~60)
      --if-up    exit 0 when the guest is not reachable, for the timer that runs
                 while the VM is stopped
    EOF
    }

    wait_for=0
    if_up=0
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --wait) wait_for="''${2:?--wait needs a number of seconds}"; shift 2 ;;
        --if-up) if_up=1; shift ;;
        -h | --help) usage; exit 0 ;;
        *) echo "winvm-provision: unknown argument: $1" >&2; usage >&2; exit 2 ;;
      esac
    done

    deadline=$(( $(date +%s) + wait_for ))
    until probe; do
      if [ "$(date +%s)" -ge "$deadline" ]; then
        if [ "$if_up" -eq 1 ]; then
          echo "winvm-provision: guest unreachable on 127.0.0.1:${toString cfg.sshPort} (VM stopped?) - nothing to do"
          exit 0
        fi
        echo "winvm-provision: guest unreachable on 127.0.0.1:${toString cfg.sshPort}" >&2
        exit 1
      fi
      sleep 2
    done

    ${readPassword}
    password=$(cat "${g.adminPasswordFile}")

    # -EncodedCommand takes the bootstrap as UTF-16LE base64: no ssh/cmd/PowerShell
    # layer ever re-quotes it; the password travels in the payload file.
    encoded=$(
      "${pkgs.glibc.bin}/bin/iconv" -f UTF-8 -t UTF-16LE "${./bootstrap.ps1}" |
        "${pkgs.coreutils}/bin/base64" -w0
    )

    echo "winvm-provision: guest up, applying generation ${generation}"
    rc=0
    payload=$("${pkgs.coreutils}/bin/mktemp")
    {
      printf '%s\n' "$password"
      "${pkgs.coreutils}/bin/base64" -w0 "${declaredScript}"
      printf '\n'
    } > "$payload"
    put_file "$payload" winvm-payload.b64 || rc=$?
    "${pkgs.coreutils}/bin/rm" -f "$payload"
    if [ "$rc" -eq 0 ]; then
      WINVM_SSH_TIMEOUT=600 run_ssh "powershell -NoProfile -EncodedCommand $encoded" < /dev/null || rc=$?
    fi

    # Read the marker back: a successful exit code is not the same thing as a
    # guest that reports the generation it was just given.
    marker=$(run_ssh 'powershell -NoProfile -Command "Get-Content C:\ProgramData\hermes\provision.json -Raw"' || true)
    if ! printf '%s' "$marker" | "${pkgs.gnugrep}/bin/grep" -q "${generation}"; then
      echo "winvm-provision: the guest does not report generation ${generation}" >&2
      [ "$rc" -eq 0 ] || echo "winvm-provision: provision exited $rc" >&2
      exit 1
    fi
    echo "winvm-provision: guest conforms to generation ${generation}"

    ${lib.optionalString g.tailscale ''
    # The guest script installs the tailnet client but cannot enrol it: the
    # preauth key is a secret and must not reach the nix store. It is read here
    # and piped on stdin, so it never appears in the store nor in a command line.
    # Enrolment success is recorded by a flag file rather than by parsing the
    # client's JSON: a path in a powershell command needs no quoting gymnastics.
    ts_key=$("${pkgs.coreutils}/bin/cat" "${g.tailscaleAuthKeyFile}" 2>/dev/null || true)
    if [ -z "$ts_key" ]; then
      echo "winvm-provision: no preauth key in ${g.tailscaleAuthKeyFile}; guest stays off the tailnet" >&2
    elif [ "$(run_ssh 'Test-Path C:\ProgramData\hermes\tailnet-enrolled' || true)" = "True" ]; then
      echo "winvm-provision: guest already enrolled on the tailnet"
    else
      # --reset is mandatory once the MSI left non-default prefs (unattended
          # Every non-default pref must be restated, and the controller can only
          # move with --force-reauth: `up --reset` throws that away and then
          # refuses. The key still arrives on stdin.
          ts_up='$k=[Console]::In.ReadLine(); Set-Location $env:ProgramFiles; & .\Tailscale\tailscale.exe up --authkey=$k --accept-dns=false --unattended --force-reauth --login-server=https://headscale.marcpartensky.com; if ($LASTEXITCODE -eq 0) { New-Item -ItemType File -Force -Path C:\ProgramData\hermes\tailnet-enrolled | Out-Null }'
      ts_encoded=$(printf '%s' "$ts_up" | "${pkgs.glibc.bin}/bin/iconv" -f UTF-8 -t UTF-16LE | "${pkgs.coreutils}/bin/base64" -w0)
      if printf '%s\n' "$ts_key" | run_ssh "powershell -NoProfile -EncodedCommand $ts_encoded"; then
        echo "winvm-provision: guest enrolled on the tailnet"
      else
        echo "winvm-provision: tailnet enrolment failed" >&2
      fi
    fi
    ''}

    # sshd_config is only read at start-up, and restarting the service from
    # inside the session would kill this very connection: let the script drop a
    # flag and restart here, then wait for the port to come back.
    need_restart=$(run_ssh 'if (Test-Path C:\ProgramData\hermes\sshd-restart-needed) { "restart" }' || true)
    if [ "$need_restart" = "restart" ]; then
      echo "winvm-provision: restarting sshd (new sshd_config)"
      # Never `Restart-Service sshd` from here: Windows kills the session's child
      # tree when the connection drops, so the stop succeeds and the start never
      # runs - sshd is left "Running" with an empty banner and every client hangs
      # in the handshake. A one-shot task owned by SYSTEM survives the session.
      run_ssh 'schtasks /create /f /tn hermes-sshd-restart /sc once /st 00:00 /ru SYSTEM /tr "cmd /c timeout /t 3 >nul & net stop sshd & net start sshd"' >/dev/null 2>&1 || true
      run_ssh 'schtasks /run /tn hermes-sshd-restart' >/dev/null 2>&1 || true
      sleep 5
      i=0
      while [ "$i" -lt 45 ]; do
        probe && break
        i=$((i + 1))
        sleep 1
      done
      probe || {
        echo "winvm-provision: sshd did not come back after the restart" >&2
        exit 1
      }
      run_ssh 'powershell -NoProfile -Command "Unregister-ScheduledTask -TaskName hermes-sshd-restart -Confirm:$false -ErrorAction SilentlyContinue; Remove-Item C:\ProgramData\hermes\sshd-restart-needed -Force -ErrorAction SilentlyContinue"' >/dev/null 2>&1 || true
      echo "winvm-provision: sshd restarted"
    fi
  '';

  # Reinstall path: the answer file + the same script, on a small ISO labelled
  # HERMESCFG. The password is substituted here, at run time, never at build.
  seed = pkgs.writeShellScriptBin "winvm-seed" ''
    set -eu
    out="''${1:-${g.seedIso}}"
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT

    ${readPassword}
    password=$(cat "${g.adminPasswordFile}")

    "${pkgs.gnused}/bin/sed" \
      -e "s|@USER@|${g.user}|g" \
      -e "s|@COMPUTERNAME@|${g.computerName}|g" \
      -e "s|@PASSWORD@|$password|g" \
      "${./autounattend.xml}" > "$work/autounattend.xml"
    cp "${declaredScript}" "$work/provision.ps1"

    "${pkgs.xorriso}/bin/xorriso" -as mkisofs -o "$out" -V HERMESCFG -J -R "$work" >/dev/null
    chmod 600 "$out"
    echo "winvm-seed: wrote $out (generation ${generation})"
    echo "winvm-seed: boot services.winvm.installMedia, the first logon runs provision.ps1"
  '';
in {
  options.services.winvm.guest = {
    enable = lib.mkEnableOption "the declared (provisioned) content of the Windows guest";

    user = lib.mkOption {
      type = lib.types.str;
      default = "hermes";
      description = "Local Windows account the declaration applies to (local admin).";
    };

    computerName = lib.mkOption {
      type = lib.types.str;
      default = "HERMESWIN";
      description = "COMPUTERNAME written into the answer file of a fresh install.";
    };

    hostUser = lib.mkOption {
      type = lib.types.str;
      default = "hermes";
      description = ''
        NixOS account that runs `winvm-provision`: it must hold an ssh key listed
        in `authorizedKeys` (it talks to the guest over 127.0.0.1).
      '';
    };

    adminPasswordFile = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/hermes/secrets/win11-admin.txt";
      description = ''
        File holding the guest's local admin password, read at run time by
        `winvm-provision` and `winvm-seed`. It is the single source of truth: the
        provisioning script resets the Windows account to it when they diverge,
        which is what makes autologin reliable. Wire it to a sops secret once the
        key is available on this host; it must stay out of the store.
      '';
    };

    authorizedKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      example = ["ssh-ed25519 AAAA... hermes@laptop"];
      description = ''
        Exact content of `C:\Users\<user>\.ssh\authorized_keys` in the guest.
        Removed keys disappear on the next run: whoever is not listed here loses
        ssh access to the guest.
      '';
    };

    shellUser = lib.mkOption {
      type = lib.types.str;
      default = "marc";
      description = ''
        Standard (non-administrator) Windows account used for interactive shells
        over ssh. It exists because `EnableLUA = 0` makes every administrator
        token unfiltered: an ssh session as the admin account would be a root
        shell, so the human-facing login is this one, a plain member of Users.
      '';
    };

    shellUserKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      example = ["ssh-ed25519 AAAA... marc@Air-de-Marc"];
      description = ''
        Exact content of the shell account's key file
        (`C:\ProgramData\ssh\keys\<shellUser>`). Empty means the account is
        created without any way in.
      '';
    };

    openSshZipUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://github.com/PowerShell/Win32-OpenSSH/releases/download/10.0.0.0p2-Preview/OpenSSH-Win64.zip";
      description = ''
        Portable OpenSSH server used when `C:\OpenSSH-Win64\sshd.exe` is missing.
        The Windows capability (`Add-WindowsCapability`) hangs for minutes and is
        not used.
      '';
    };

    python = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Install Python (user scope, on PATH) when `python.exe` is missing.";
    };

    pythonInstallerUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://www.python.org/ftp/python/3.13.9/python-3.13.9-amd64.exe";
      description = "Pinned Python installer, used when `python` is enabled.";
    };

    zellij = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Install zellij in `C:\ProgramData\hermes\bin` and put that directory on
        the machine PATH, so a session survives a dropped ssh client and several
        clients can attach to the same one. zellij ships a native Windows binary;
        tmux would need WSL or MSYS2, i.e. a Linux shell instead of the Windows
        one this VM exists for (`btsh` is a Windows console script).
      '';
    };

    tailscale = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Install the tailnet client in the guest so it becomes its own node, named
        by the controller as `winvm`. Reaching it then costs one mesh hop instead
        of ssh-into-the-laptop-then-loopback, and it works from any node.
      '';
    };

    tailscaleMsiUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://pkgs.tailscale.com/stable/tailscale-setup-1.98.10-amd64.msi";
      description = "Pinned tailnet client installer, used when `tailscale` is enabled.";
    };

    tailscaleLoginUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://headscale.marcpartensky.com";
      description = ''
        Controller pinned by MSI policy, so the guest cannot fall back to
        Tailscale Inc. Written to HKLM:\SOFTWARE\Policies\Tailscale.
      '';
    };

    tailscaleAuthKeyFile = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/hermes/.hermes/winvm-tailscale-authkey";
      description = ''
        File holding the preauth key, read by the launcher and piped to the guest
        on stdin: never in the store, never on a command line. Absent means the
        guest stays unenrolled and the launcher says so.
      '';
    };

    zellijZipUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://github.com/zellij-org/zellij/releases/download/v0.46.1/zellij-x86_64-pc-windows-msvc.zip";
      description = "Pinned zellij release zip, used when `zellij` is enabled.";
    };

    seedIso = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/hermes/vms/cfg.iso";
      description = "Where `winvm-seed` writes the HERMESCFG ISO (holds the admin password: keep it 0600).";
    };

    interval = lib.mkOption {
      type = lib.types.str;
      default = "15min";
      description = ''
        Re-application period. The timer no-ops in milliseconds while the VM is
        stopped, so a short interval costs nothing on a machine where the guest is
        usually off.
      '';
    };
  };

  config = lib.mkIf (cfg.enable && g.enable) {
    assertions = [
      {
        assertion = g.authorizedKeys != [];
        message = "services.winvm.guest.authorizedKeys must list at least one key, otherwise provisioning locks the guest out of ssh.";
      }
    ];

    environment.systemPackages = [provision seed];

    systemd.services.winvm-provision = {
      description = "Converge the Windows test VM to services.winvm.guest";
      wants = ["network-online.target"];
      after = ["network-online.target"];
      serviceConfig = {
        Type = "oneshot";
        User = g.hostUser;
        ExecStart = "${provision}/bin/winvm-provision --if-up";
      };
    };

    systemd.timers.winvm-provision = {
      description = "Re-apply the declared Windows guest state";
      wantedBy = ["timers.target"];
      timerConfig = {
        OnBootSec = "3min";
        OnUnitActiveSec = g.interval;
        Unit = "winvm-provision.service";
      };
    };
  };
}