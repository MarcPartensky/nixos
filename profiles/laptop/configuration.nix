{inputs, config, lib, pkgs, ...}: {
  imports = [
    ../../hosts/laptop/disko.nix

    # Mandatory Chromium policies of the agent browser (marc's Zen prefs
    # ported): Chromium only reads them from the system.
    ../../modules/nixos/chromium-hermes.nix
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
    # described here, `winvm` in the system profile launches it in the session
    # with a native window, and the Bluetooth radio listed below is handed to
    # the guest so BLE tests run inside Windows.
    ../../modules/nixos/winvm
  ];

  services.winvm = {
    enable = true;
    memory = 5120;
    cpus = 4;
    usbDevices = [{vendorId = "8087"; productId = "0aaa";}];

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
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMdX5m7b8xWL/9ZUeFRxahB4YY0v2rAV5CCFv8xTOlUh marc@Air-de-Marc"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKF3huPUXHP6P6SBXHHw9k7HGh6Cs8ntoRk2pnqrG2Hc hermes@tower hermes@tower winvm"
      ];
    };
  };

  my.chromiumHermesPolicies.enable = true;

  # marc's home profile is standalone on this host (HM=marc@laptop just home),
  # so `nixos-rebuild switch` never reaches it: install the browser itself
  # system-wide instead. Same core as the macOS side.
  my.chromiumHermesPolicies.browser.enable = true;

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

  # Automatic store GC: this host had NONE, while it is the fleet's main
  # builder, so its store grew until the pool sat at 97% (13 GiB free of 448)
  # and every dataset answered AVAIL 0B. Same policy as tower, the deck and the
  # VPS: a weekly GC that keeps two weeks of rollbacks. Expect the freed space
  # to show up late rather than at the first run: while an auto snapshot still
  # references a deleted store path, GC hands nothing back to the pool (see the
  # USB SSD note below, and the tiers in modules/nixos/zfs).
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };
  nix.optimise.automatic = true;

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

  systemd.services.ssd-release-udiskie = {
    description = "Release the udiskie mount of the USB SSD before mnt-ssd.mount";
    wantedBy = [ "multi-user.target" ];
    wants = [ "mnt-ssd.mount" ];
    before = [ "mnt-ssd.mount" ];
    unitConfig.ConditionPathIsMountPoint = "/run/media/marc/exfat";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.util-linux}/bin/umount -l /run/media/marc/exfat";
    };
  };

  # The Windows test VM runs as user hermes and has no network of its own to
  # fall back on: to stay reachable it needs a real radio. QEMU can only give
  # it one by claiming the internal USB Bluetooth adapter with `usb-host`, and
  # /dev/bus/usb nodes are root:root by default. Hand that single device to the
  # hermes group (0660) so the VM can run a btsh BLE node; nothing is paired on
  # this host and bluetoothd is unused headless, so losing the adapter while
  # the VM runs costs nothing. Ids: 8087:0aaa Intel 9460/9560 Jefferson Peak.
  services.udev.extraRules = ''
    SUBSYSTEM=="usb", ATTR{idVendor}=="8087", ATTR{idProduct}=="0aaa", MODE="0660", GROUP="hermes"
  '';

  # One-shot: apply the new USB rule to devices already enumerated (the rule
  # itself is declarative above; a switch restarts systemd-udevd but does not
  # re-trigger existing devices).
  # Immediate application of the USB rule (tmpfiles runs as root, outside the
  # activation sandbox, and re-runs on every switch).
  systemd.services.hermes-bt-perms = {
    description = "Hand the Intel Bluetooth USB node to the hermes group";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      for d in /sys/bus/usb/devices/*; do
        [ -r "$d/idVendor" ] || continue
        [ "$(cat "$d/idVendor")" = "8087" ] || continue
        [ "$(cat "$d/idProduct")" = "0aaa" ] || continue
        node="/dev/bus/usb/$(printf %03d "$(cat "$d/busnum")")/$(printf %03d "$(cat "$d/devnum")")"
        chgrp hermes "$node" && chmod 0660 "$node"
      done
    '';
  };

  # Agent control of this machine's compositor. The socket is the security
  # boundary: niri actions can spawn processes as marc, so only the hermes
  # group gets 0660 on /run/hermes-niri/niri.sock (see the module header).
  # Usage from tower: NIRI_SOCKET=/run/hermes-niri/niri.sock niri msg -j windows
  my.niriIpcBridge.enable = true;

  system.activationScripts.hermesBtTrigger.text = ''
    ${pkgs.udev}/bin/udevadm control --reload-rules 2>/dev/null || true
    ${pkgs.udev}/bin/udevadm trigger --action=change --subsystem-match=usb 2>/dev/null || true
    sleep 1
  '';
}
