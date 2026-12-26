{inputs, config, lib, pkgs, ...}: {
  # Host name: without this the profile fell back to the NixOS default
  # ("nixos"), so the machine answered to `nixos` while every other host
  # (tailscale node, ssh alias, /etc/hosts entries) calls it `laptop`.
  networking.hostName = "laptop";

  # Rust desktop backend, see the hermes-rust-serve import below.
  services.hermes-rust-serve.enable = true;

  # Leaner ZFS snapshot retention than the shared module (2/6/7/4/2): this
  # 512G build host churns tens of GiB of build trees per day, and in
  # Dec 2026 the long tiers pinned 170G of deleted trees on nixos/root
  # (pool at 96%, 590M avail) until 81 snapshots were destroyed by hand.
  # keep=0 disables a tier in zfstools: no creation, cleanup keeps none.
  services.zfs.autoSnapshot.hourly = lib.mkForce 2;
  services.zfs.autoSnapshot.daily = lib.mkForce 2;
  services.zfs.autoSnapshot.weekly = lib.mkForce 1;
  services.zfs.autoSnapshot.monthly = lib.mkForce 0;

  imports = [
    ../../hosts/laptop/disko.nix

    # Mandatory Chromium policies of the agent browser (marc's Zen prefs
    # ported): Chromium only reads them from the system.
    ../../modules/nixos/chromium-hermes.nix
    # Claude Code confined to the launched directory: managed settings in
    # /etc/claude-code (unoverridable by a repo) + pinned recent binary.
    # modules/claude-code-confine.nix, shared with nix-darwin.
    ../../modules/claude-code-confine.nix
    # niri IPC bridge: same socket-activated proxy as tower, so the Hermes
    # account can drive this machine's compositor (focus/move/fullscreen
    # windows) instead of only pushing pages through CDP.
    ../../modules/nixos/niri-ipc-bridge
    # Element Desktop: moved off tower. Same themed build as tower's (Element
    # Web patched with hermes-desktop.css), same niri session, so marc keeps his
    # Matrix client while tower stops rendering an Electron window (57 % of a
    # core at idle). The E2EE store (~/.config/Element) has to be carried over
    # explicitly: a fresh login asks for the recovery phrase.
    ../../modules/nixos/element-desktop
    # Claude Desktop (official Linux .deb, repacked): the consumer Claude
    # app, findable as "Claude" in the launcher like on macOS. See module.
    ../../modules/nixos/claude-desktop
    # capi desktop: one window over https://capi.intra.marcpartensky.com, the
    # tailnet twin (no Pangolin SSO hop, no browser tab). Tauri + system
    # WebKitGTK, no Electron bundle. See the module.
    ../../modules/nixos/capi-desktop
    # Claude Desktop (official Linux .deb, repacked): the consumer Claude
    # app, findable as "Claude" in the launcher like on macOS. See module.
    ../../modules/nixos/claude-desktop
    # Fractal: native Rust Matrix client (GTK4 + matrix-rust-sdk), the Linux
    # counterpart of Mactrix. Cached binary from nixpkgs, no compile. See the
    # module for why not Tesseract/Robrix/Lightning (no nixpkgs package, and
    # the homeserver has no sliding sync endpoint).
    ../../modules/nixos/fractal
    # hermes may run `home-manager switch --flake ...#marc@laptop` as marc: the
    # desktop profile (niri, Hermes Desktop) is deployed by the agent itself.
    ../../modules/nixos/hermes-marc-home
    ../../hosts/laptop/hardware-configuration.nix
    # Voice synthesis MCP server (Phonon, Kokoro, OmniVoice, Ming,
    # Chatterbox, Breeze): the engines, the weights and the RTX 3060 are on the
    # laptop, so all voice generation goes through it. tower's agent
    # connects to it over HTTP on the tailnet (100.64.0.4:8092/mcp); the port is
    # open only on tailscale0.
    ../../services/tts-mcp

    # Local LLM providers consumed by Hermes from tower (custom_providers
    # laptop-llama :8080 and laptop-abl :8083). The llm-server system module
    # had disappeared from the repo (the unit was still running from /nix/store): it is
    # rewritten here. The model yaml stays /var/lib/llm-server/llama-swap.yaml,
    # editable without a rebuild; 8083 is a hermes user unit.
    ../../services/llm-server

    # pqbox backups (default producer: see the block below).
    ../../services/backup-pqbox

    # Hermes fallback: state copy from tower, automatic failover, and
    # publication of the fallback gateway on the tailnet (cf. block below).
    ../../services/hermes-fallback
    # Hermes Rust desktop backend (hermes-serve) on loopback: same unit
    # as on tower, ready to receive the hermes-rust.intra backend by a
    # one-line intra-hosts edit (modules/intra-hosts.nix).
    ../../services/hermes-rust-serve

    # Immich machine learning on the 3060: tower has no GPU and the nixpkgs
    # package is CPU-only, so we recompile onnxruntime with CUDA here (see the
    # module for the override chain). The Immich server stays on tower and
    # comes to fetch the embeddings on 100.64.0.4:3003.
    ../../services/immich-ml

    # Gaming and game streaming (Steam on the 3060, Sunshine -> Moonlight on
    # the Mac over the tailnet, GPU game mode). See the module.
    ../../hosts/laptop/gaming.nix

    # Windmill worker: the ad-hoc job runner for this machine. Jobs are PULLED
    # from the fleet's Postgres on tower (100.64.0.3), never pushed by a git
    # server, and they run with the host's own toolchains: /nix, /etc/nix and
    # /run/current-system are mounted into the worker container.
    ../../services/windmill

    # Jellyfin, second instance (local only, 8096): tower's module is bound to
    # its AMD iGPU, its /srv/media tree, its Zitadel SSO and its Pangolin
    # route, none of which exist here. The admin account is created from a
    # sops password by a oneshot, not by a human in the web wizard.
    ../../services/jellyfin-laptop

    # Windows 11 test VM (preinstalled qcow2, no NixOS guest): the machine is
    # described here and `winvm` in the system profile launches it in the
    # session with a native window. The internal Bluetooth radio (Intel
    # 8087:0aaa) IS passed through to the guest (usbDevices below): Marc
    # wants the guest itself to accept a Bluetooth connection, so the host
    # gives up hci0 while the VM runs. The host HFP SCO link tower <-> laptop
    # therefore only works with the VM stopped; that is the passthrough
    # working, not a Bluetooth outage.
    ../../modules/nixos/winvm
    # qemu as hermes must open the laptop radio for the guest passthrough
    # (8087:0aaa): udev 0666 + a oneshot service, same shape as the deck.
    ./bt-passthrough.nix
    # `winvm-hfp`: the same guest with its sound wired to tower (datap).
    ./winvm-hfp.nix
    # VS Code + harness extensions (Claude Code, Codex) system-wide: marc's
    # home is standalone here, so the editor itself is installed by the
    # system profile like the browser above.
    ../../modules/nixos/vscode
  ];

  services.winvm = {
    enable = true;
    memory = 5120;
    cpus = 4;
    # Headless like the deck and like the hand launcher this replaces
    # (winvm.sh used -display none): the generated `winvm` must boot from
    # an ssh session, where a gtk display cannot open.
    display = "none";
    usbDevices = [{vendorId = "8087"; productId = "0aaa";}];
    extraQemuArgs = [
      "-audiodev" "none,id=audio1"
      "-device" "intel-hda,id=audio1"
      "-device" "hda-duplex,id=audio1-0,bus=audio1.0,audiodev=audio1"
    ];

    # What lives INSIDE the guest is declared too (modules/nixos/winvm/guest.nix):
    # `winvm-provision` pushes it over ssh and the timer re-applies it, so
    # autologin, sshd and its keys survive a manual poke in Windows. The list
    # below is the exact content of the guest's authorized_keys:
    #   hermes@tower   the agent's own key (tower -> laptop -> guest);
    #   hermes@laptop  this host, so the timer can push without a jump host;
    #   marc@Air-de-Marc  marc's Mac, for the Alacritty/zellij window that shows
    #                  the Windows shell.
    guest = {
      enable = true;
      authorizedKeys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKF3huPUXHP6P6SBXHHw9k7HGh6Cs8ntoRk2pnqrG2Hc hermes@tower hermes@tower winvm"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMTNk2eJYoD87QP/Ajg6iCX/EwYCjVVvoTfTAFqh2qnW hermes@laptop"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMdX5m7b8xWL/9ZUeFRxahB4YY0v2rAV5CCFv8xTOlUh marc@Air-de-Marc"
      ];

      # `ssh winvm` from the Mac lands on this account, not on the admin one:
      # EnableLUA=0 makes every administrator token unfiltered inside the guest,
      # so an admin shell would be a root shell. This one is a member of Users
      # and nothing else, password-less (key-only).
      shellUser = "marc";
      shellUserKeys = [
      # One key per main machine of the tailnet, so `ssh deck-win`
      # (modules/home/ssh) works the same from laptop, tower, deck and Mac.
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBImkzZ1B3q4xKNacgTfEo4hxnWUFgKvCS3R6TaWt2+b marc@laptop"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAkrh5qlOm1ywCaAHzZujK9G4S5ivoUt0lmqU1j+ktUb marc@tower"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDdrAhHKojj73YJSq4J9rCi2EgaYV+aW5undhH50p45p marc@deck"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMdX5m7b8xWL/9ZUeFRxahB4YY0v2rAV5CCFv8xTOlUh marc@Air-de-Marc"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKF3huPUXHP6P6SBXHHw9k7HGh6Cs8ntoRk2pnqrG2Hc hermes@tower hermes@tower winvm"
      ];
    };
  };

  my.chromiumHermesPolicies.enable = true;

  # Claude Code confined to the launched directory: managed settings in
  # /etc/claude-code (unoverridable by a repo). No second package here:
  # services/hermes already installs claude-code 2.1.325 system-wide on
  # this host (enableAgent below), and that newer build takes the write
  # block (>= 2.1.314) the sadjow pin lacks. modules/claude-code-confine.nix,
  # shared with nix-darwin.
  my.claudeCodeConfine = {
    enable = true;
    installPackage = false;
  };

  # marc's home profile is standalone on this host (HM=marc@laptop just home),
  # so `nixos-rebuild switch` never reaches it: install the browser itself
  # system-wide instead. Same core as the macOS side.
  my.chromiumHermesPolicies.browser.enable = true;

  # Supersonic, the Navidrome/Octo music client (same client as on the Mac,
  # modules/home/supersonic): installed system-wide for the same reason as
  # the browser above, so the binary and its desktop entry survive even if
  # the standalone home is not re-activated. The home module (laptop only)
  # seeds ~/.config/supersonic once and installs the same package in
  # marc's profile.
  environment.systemPackages = [pkgs.supersonic];

  services.windmillFleet = {
    enable = true;
    role = "worker";
    dbHost = "100.64.0.3";
    workerGroup = "laptop";
    # One worker: the 3060 and the RAM are shared with the LLM pool and tts-mcp.
    workers = 1;
    baseUrl = "https://windmill.marcpartensky.com";
  };

  # Voice MCP server: the engines live in the ~/tts-bench test bench
  # (pip venvs, weights already downloaded) and the worker runs IN the interpreter
  # of each engine. Phonon and Kokoro are CPU, the other four take the
  # 3060, shared with llama-swap (hence the VRAM report in `status`).
  services.tts-mcp.enable = true;

  # OpenAI-compatible facade on 8093: this is what Open Notebook consumes
  # (credential "laptop-tts", base_url http://100.64.0.4:8093/v1). Before the
  # first switch that enables this option, stop the provisional user unit:
  #   systemctl --user disable --now tts-openai.service
  # otherwise the two processes fight over the port.
  services.tts-mcp.openaiBridge.enable = true;

  services.llm-server.enable = true;

  services.immich-ml.enable = true;

  # ========================================================================
  # pqbox BACKUPS: it is the LAPTOP that produces them by default.
  # The PostgreSQL dump and the Hermes state stay on tower, but the
  # expensive work (zstd -19 --long=27 on ~1 GB, then ML-KEM encryption) runs here:
  # 12 threads idle, 208 GB free, on permanently (uptime 4 d measured
  # on 14/11/2026), while tower is at 26 load with marc on it.
  # The transfer goes through SSH (paramiko) in streaming: tower's PostgreSQL
  # is not exposed on the network, its pg_hba refuses everything outside 127.0.0.1.
  # Tower keeps a run at 05:00 that does nothing if an archive of less than
  # 4 h already exists (services.backup-pqbox.skipIfFresh there).
  # Prerequisites verified on 14/11/2026: key ~hermes/.ssh/id_ed25519 of the laptop
  # authorized on tower (and /var/lib/hermes of tower at 2755, sshd StrictModes
  # refused the key as long as the home was group-writable).
  # ========================================================================
  services.backup-pqbox = {
    enable = true;
    pgRemoteHost = "tower";
    stateRemoteHost = "tower";
    coeurAt = "*-*-* 03:10:00";
  };

  # AdGuard is NOT imported on the laptop (services/laptop.nix does not import
  # ./adguard): nothing listens on 53 and the module only added one
  # more sops manifest. Resolution goes through the VPS. Settings kept
  # as a comment for the day the module comes back.
  # services.dnsFilter.bindHosts = [ "127.0.0.1" "100.64.0.4" ];

  # The default sops file comes from profiles/common (secrets/common.yml).
  # A laptop-specific file existed here, commented out and never reachable:
  # no creation rule matched secrets/laptop.yml, so nothing could re-encrypt it
  # and the laptop had no key for it. Removed on 28/11/2026.

  # ========================================================================
  # SLEEP CUT: the laptop serves as a render node (GPU TTS, podcasts)
  # and Windmill worker; a sleep mid-job kills the work in progress
  # (ssh session lost, wav missing, log mute, nothing in the log).
  #
  # `AllowSuspend = false` is NOT enough: the systemd targets stay
  # `linked` and `systemctl suspend` still goes through. Masking them (symlink to
  # /dev/null) is what really blocks it.
  # ========================================================================
  systemd.sleep.settings.Sleep = {
    AllowSuspend = false;
    AllowHibernation = false;
    AllowHybridSleep = false;
    AllowSuspendThenHibernate = false;
  };
  systemd.targets.sleep.enable = false;
  systemd.targets.suspend.enable = false;
  systemd.targets.hibernate.enable = false;
  systemd.targets.hybrid-sleep.enable = false;
  systemd.targets.suspend-then-hibernate.enable = false;

  # logind: nothing triggers sleep anymore, lid included. The Handle*
  # are only re-read at a logind restart, but the masked targets
  # are already enough: do not restart logind remotely.
  services.logind.settings.Login = {
    IdleAction = "ignore";
    HandleLidSwitch = "ignore";
    HandleLidSwitchDocked = "ignore";
    HandleLidSwitchExternalPower = "ignore";
    HandleSuspendKey = "ignore";
    HandleHibernateKey = "ignore";
    HandlePowerKey = "poweroff"; # short press: clean shutdown (default)
    HandlePowerKeyLongPress = "poweroff";
  };

  # Wifi powersave is enough to cut an ssh session mid-render.
  networking.networkmanager.wifi.powersave = false;

  # ========================================================================
  # HERMES FALLBACK: the laptop is the second host able to serve the agent
  # when tower is unreachable. The gateway is INSTALLED but stopped at boot
  # (empty wantedBy); services/hermes-fallback copies tower's state every
  # night, probes tower every 60 s and starts the gateway after 5 min without
  # response, then publishes it on the tailnet (nginx 9124 -> gateway 9123).
  # The VPS remains the other source of truth: it does not serve as fallback.
  # ========================================================================
  services.hermes.enableAgent = true;
  services.hermesFallback.enable = true;

  # Installed but not started: the watchdog starts it, or marc.
  systemd.services.hermes-agent.wantedBy = lib.mkForce [];

  # secrets/hermes-gemini.yml only has tower's age key as recipient:
  # declaring it here would make setupSecrets fail and thus the WHOLE activation.
  # The gemini provider therefore stays inactive on the fallback (deepseek by default).
  services.hermes.enableGeminiToken = false;

  # Same story for secrets/deepseek.yml (tower's age key only). The fallback
  # therefore runs WITHOUT a DeepSeek token: its deepseek provider answers 401 and
  # must lean on the local providers (laptop-llama). Do not turn this back on
  # before making the laptop a recipient of that file, or activation aborts
  # before the udev rules and the services.
  services.hermes.enableDeepseekToken = false;

  # Same for the NanoGPT key (secrets/hermes-nanogpt.yml, tower's age key
  # only). Default is false already, kept explicit so a future default flip
  # cannot break activation.
  services.hermes.enableNanogptToken = false;

  # The Matrix token is single-host for a material reason: two gateways
  # connected with the same token fight over the connection and the
  # E2EE sessions diverge. The fallback speaks via the webapp and the API, not via Element.
  services.hermes.enableMatrixToken = false;

  # The mem0 embeddings run on the 3060 shared with tts-mcp and
  # llama-swap (6 GB): on the fallback, nomic-embed-text goes to CPU (137 M
  # parameters, invisible in use) rather than risk a GPU OOM.
  # nixpkgs 26.05 removed services.ollama.acceleration: it is the PACKAGE that
  # chooses the backend (ollama-cpu instead of ollama-cuda).
  services.ollama.package = lib.mkForce pkgs.ollama-cpu;

  # Automatic store GC, aligned with the VPS (anywhere) policy: daily at
  # 06:30 (the laptop builds daily, unlike the weekly tower/deck cadence)
  # with 14d of rollbacks kept. The older-than window alone is not enough
  # here: 41 system generations were pinned by leftover gcroots/auto
  # links (one per system-*-link, still valid symlinks, see below) plus
  # the profile symlinks themselves, which kept every old closure live
  # and left 10,304 dead paths / 167.8 GiB NAR unreachable by the weekly
  # run (measured 18/12/2026). The pre-start hook below deletes system
  # generations by number instead of age: on this NixOS the age form
  # (--delete-generations <Nd>) silently matches nothing, so the hook
  # lists generations and drops every number except the current one
  # and the last 10 created at least 14 days ago (the 04/12 batch and
  # newer stay), then drops auto roots whose target is gone. optimise
  # runs right after GC.
  # freed space still shows up late while an auto snapshot references a
  # deleted store path (see modules/nixos/zfs for the lean laptop tiers).
  nix.gc = {
    automatic = true;
    dates = "6:30";
    options = "--delete-older-than 14d";
  };
  nix.optimise = {
    automatic = true;
    dates = ["06:45"];
  };
  systemd.services.nix-gc.serviceConfig.ExecStartPre = lib.mkForce (pkgs.writeShellScript "nix-gc-prune-old-generations" ''
    # By number, not by age: --delete-generations <Nd> matched nothing
    # on this Nix (2.34.8), the number form works. Keep the current
    # generation and the last 10 created at least 14 days ago.
    current=$(basename "$(readlink /nix/var/nix/profiles/system)" | sed 's/^system-//; s/-link$//')
    nix-env -p /nix/var/nix/profiles/system --list-generations 2>/dev/null | while read -r num date time mark; do
      [ -n "$num" ] || continue
      [ "$num" = "$current" ] && continue
      created=$(date -d "$date $time" +%s 2>/dev/null) || continue
      [ $(( $(date +%s) - created )) -gt 1209600 ] || continue
      nix-env -p /nix/var/nix/profiles/system --delete-generations "$num" 2>/dev/null || true
    done
    for link in /nix/var/nix/gcroots/auto/*; do
      [ -L "$link" ] || continue
      target=$(readlink "$link")
      case "$target" in
        /nix/var/nix/profiles/system-*-link)
          [ -e "$target" ] || rm -f "$link" ;;
      esac
    done
  '');

  # ========================================================================
  # USB SSD (Crucial X9 4 TB, exfat, /dev/sdb1): the LLM models live there.
  #
  # 29/11/2026: the pool had filled up to 100% and was no longer writable at
  # all (avail 0B on every dataset, ZFS slop space reached) because
  # zfs-auto-snapshot kept the blocks of every deleted nix store path
  # (102 GiB on nixos/nix, 19.7 GiB on nixos/root): deleting live data freed
  # nothing as long as a snapshot still referenced it. The model directories
  # were moved to the SSD (llama-swap.yaml points at
  # /mnt/ssd/models/llm-server) and the auto snapshots were dropped, which
  # handed ~218 GiB back to the pool. modules/nixos/zfs keeps its 5 schedules,
  # so the snapshot history rebuilds itself from there.
  #
  # Mount options: uid=1000 (marc) + umask=000 so that hermes can write here
  # without root. udiskie mounts the same device on /run/media/marc/exfat as
  # soon as it shows up and mount(8) then refuses a second mount ("already
  # mounted"), hence ssd-release-udiskie which releases it before mnt-ssd.mount.
  # ========================================================================
  fileSystems."/mnt/ssd" = {
    device = "/dev/disk/by-uuid/EFFF-FBB3";
    fsType = "exfat";
    options = [ "nofail" "x-systemd.device-timeout=10" "uid=1000" "gid=100" "umask=000" ];
  };

  # Second partition of the same USB SSD (created in the unallocated space of
  # the exfat disk): ext4 for Steam/Proton games, which need symlinks and
  # exec bits exfat cannot provide. Same udiskie race as /mnt/ssd above, hence
  # the matching release unit.
  fileSystems."/mnt/games" = {
    device = "/dev/disk/by-uuid/6613a41c-ac3e-480b-86da-8d8e40b3cd1c";
    fsType = "ext4";
    options = ["nofail" "x-systemd.device-timeout=10"];
  };

  systemd.services.games-release-udiskie = {
    description = "Release the udiskie mount of the games partition before mnt-games.mount";
    wantedBy = ["multi-user.target"];
    wants = ["mnt-games.mount"];
    before = ["mnt-games.mount"];
    unitConfig.ConditionPathIsMountPoint = "/run/media/marc/games";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.util-linux}/bin/umount -l /run/media/marc/games";
    };
  };

  systemd.services.ssd-release-udiskie = {
    description = "Release the udiskie mount of the USB SSD before mnt-ssd.mount";
    wantedBy = [ "multi-user.target" ];
    wants = [ "mnt-ssd.mount" ];
    before = [ "mnt-ssd.mount" ];
    unitConfig.ConditionPathIsMountPoint = "/run/media/marc/exfat";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      # Only that SSD: another drive can carry the same "exfat" label (the one
      # with the Steam games does), and it must stay mounted.
      ExecCondition = pkgs.writeShellScript "is-the-models-ssd" ''
        [ "$(${pkgs.util-linux}/bin/findmnt -no UUID /run/media/marc/exfat)" = "EFFF-FBB3" ]
      '';
      ExecStart = "${pkgs.util-linux}/bin/umount -l /run/media/marc/exfat";
    };
  };

  # The internal Bluetooth radio stays on the host: bluetoothd owns it, it
  # keeps its own MAC BD address (B0:A4:60:8B:38:F4), and it pairs
  # independently from tower (44:AF:28:F4:AA:23). It must never be claimed
  # by the Windows VM with usb-host: that unregisters hci0 on the host and
  # kills the HFP SCO link to tower. The radio is therefore bound to btusb
  # and no udev rule hands its USB node to the VM user.

  # Agent control of this machine's compositor. The socket is the security
  # boundary: niri actions can spawn processes as marc, so only the hermes
  # group gets 0660 on /run/hermes-niri/niri.sock (see the module header).
  # Usage from tower: NIRI_SOCKET=/run/hermes-niri/niri.sock niri msg -j windows
  my.niriIpcBridge.enable = true;

  # HFP-IP test link: SSH through the tunnel needs minutes to complete
  # kex/auth at ~100 bit/s effective, far past the 120 s default grace
  # (sshd killed the connection mid-handshake, EXEC-67). 600 s here
  # only; tower keeps the hardened default.
  services.openssh.settings.LoginGraceTime = "600";

  # No Bluetooth udev trigger on activation: the radio is host-owned and
  # already enumerated; re-triggering USB here would disturb a live SCO link.
}
