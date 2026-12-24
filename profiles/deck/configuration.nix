{
  lib,
  pkgs,
  inputs,
  config,
  ...
}:
let
  # capi on the Deck: it is a web app, so "installing" it is a Steam shortcut
  # that opens the browser on the catalogue, in app mode (no tabs, no address
  # bar) and in its OWN profile — the agent browser (chromium-hermes) owns
  # $HOME/.chromium-hermes-agent and the CDP port, two instances must not share
  # a profile.
  #
  # The pad: miam (a capi sub-app) reads the Deck's controller through the Web
  # Gamepad API (web/src/gamepad.js). That only works while Steam Input passes
  # a real controller through; if the shortcut keeps Steam's keyboard/mouse
  # template, the same pad drives miam's keyboard controls instead. Both play,
  # so no launch flag is needed here.
  capiBrowser = pkgs.writeShellScriptBin "capi" ''
    exec ${pkgs.ungoogled-chromium}/bin/ungoogled-chromium \
      --app=https://capi.marcpartensky.com/ \
      --user-data-dir="$HOME/.local/share/capi-browser" \
      --ozone-platform-hint=auto \
      --start-fullscreen \
      --no-first-run \
      --no-default-browser-check \
      "$@"
  '';

  # Root disk maintenance for the hermes agent, declared here so the agent
  # never receives a general sudo right on the Deck: one fixed script in the
  # store, two subcommands only. The agent account cannot read marc's 0700
  # folders and cannot write to his Steam library, while the internal NVMe
  # filled to 99% (2026-12-15) with abandoned Steam downloads and folders
  # only marc can read.
  hermesDeckSpace = pkgs.writeShellApplication {
    name = "hermes-deck-space";
    runtimeInputs = with pkgs; [ coreutils findutils ];
    text = ''
      set -u
      base="/home/marc/.local/share/Steam/steamapps/downloading"
      case "''${1:-}" in
        audit)
          # Read-only: sizes of marc's home, biggest first (root reads the
          # 0700 folders the agent account cannot).
          du -x -h --max-depth=2 /home/marc 2>/dev/null | sort -hr | head -n 80 || true
          ;;
        start-sunshine)
          # Start (or restart) the marc user unit that activation does not
          # retro-start when the graphical session is already up.
          ${pkgs.systemd}/bin/systemctl --user -M marc@ restart sunshine.service
          ;;
        purge-stale-downloads)
          # Delete per-app download folders untouched for over 7 days.
          # Recent or merely paused downloads are kept.
          for d in "$base"/*/; do
            [ -d "$d" ] || continue
            id="$(basename "$d")"
            case "$id" in
              *[!0-9]*|"") continue ;;
            esac
            if [ -n "$(find "$d" -mmin -10080 -print -quit 2>/dev/null)" ]; then
              echo "keep (touched within 7 days): $id"
              continue
            fi
            echo "delete stale download $id ($(du -sh "$d" | cut -f1)): $d"
            rm -rf -- "$d"
          done
          ;;
        browser-metrics)
          # Inspection of the agent Chromium profile telemetry folder (the
          # 179 GB unknown on the internal NVMe, 2026-12-15).
          d="/home/marc/.chromium-hermes-agent/BrowserMetrics"
          echo "files: $(find "$d" -type f | wc -l)"
          du -h --max-depth=2 "$d"
          find "$d" -type f -printf '%s bytes  %TY-%Tm-%Td\n' | sort -rn | head -n 20
          ;;
        purge-browser-metrics)
          # Chromium telemetry files only, not modified in the last hour;
          # a running browser's active metrics file keeps being touched
          # and is therefore kept.
          d="/home/marc/.chromium-hermes-agent/BrowserMetrics"
          find "$d" -type f -name 'BrowserMetrics*' -mmin +60 -print -delete
          echo "remaining: $(du -sh "$d")"
          ;;
        install-cs2|cs2-status)
          # Trigger (or poll) the free Counter-Strike 2 install (app 730) in
          # marc's running Steam client. Steam URI handlers (-silent) enqueue
          # the download without grabbing focus; status reads the manifest
          # and the per-app download folder. ~71 GiB on disk, ~57 GiB to
          # download; the internal NVMe had 138G free on 2026-12-22.
          manifest="/home/marc/.local/share/Steam/steamapps/appmanifest_730.acf"
          if [ -f "$manifest" ]; then
            echo "CS2 manifest present:"
            grep -E '"name"|"StateFlags"|"BytesDownloaded"|"BytesToDownload"|"BytesDownloadedDisk"|"BytesToDownloadDisk"' "$manifest" || true
          else
            echo "CS2 not installed yet (no manifest_730)"
          fi
          dl="/home/marc/.local/share/Steam/steamapps/downloading/730"
          if [ -d "$dl" ]; then
            echo "download dir: $(du -sh "$dl" 2>/dev/null | cut -f1)"
          fi
          if [ "''${1:-}" = "install-cs2" ]; then
            if pgrep -u marc -f "steamui|steam.sh" >/dev/null 2>&1; then
              echo "triggering steam://install/730 as marc (silent)..."
              runuser -u marc -- env HOME=/home/marc USER=marc LOGNAME=marc \
                XDG_RUNTIME_DIR=/run/user/1000 \
                DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus \
                DISPLAY=:0 \
                ${pkgs.systemd}/bin/systemd-run --user --machine=marc@ \
                --setenv=HOME=/home/marc --setenv=XDG_RUNTIME_DIR=/run/user/1000 \
                --setenv=DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus \
                --setenv=DISPLAY=:0 \
                /run/current-system/sw/bin/steam -silent steam://install/730 2>&1 || true
              echo "trigger sent (also try: steam steam://install/730 from marc session)"
            else
              echo "Steam is not running as marc; start Steam first, then retry"
              exit 1
            fi
          fi
          ;;
        *)
          echo "usage: hermes-deck-space audit|start-sunshine|purge-stale-downloads|browser-metrics|purge-browser-metrics|install-cs2|cs2-status" >&2
          exit 2
          ;;
      esac
    '';
  };
in
{
  imports = [
    inputs.steam-config-nix.nixosModules.default

    # Mandatory Chromium policies of the agent browser (marc's Zen prefs
    # ported): Chromium only reads them from the system.
    ../../modules/nixos/chromium-hermes.nix
    inputs.disko.nixosModules.disko
    inputs.sops.nixosModules.sops
    ../../modules/nixos/nixos-rebuild-gated
    # hermes may activate marc's home-manager profile AS marc (never as
    # root): own rule in modules/nixos/hermes-marc-home. Lets hermes deploy
    # `marc@deck` (homeConfigurations."marc@deck") by itself, same as on
    # tower, instead of handing marc a command to run.
    ../../modules/nixos/hermes-marc-home
    ../../users.nix
    ../../hosts/deck/disko.nix
    ../../hosts/deck/hardware-configuration.nix
    ../../modules/nixos/networking
    ../../modules/nixos/pipewire
    ../../modules/nixos/xdg
    ../../modules/nixos/jovian
    ../../services/eternal-terminal
    ../../services/matrix-conduit
    ../../services/nginx-matrix
    ../../services/llm-steamdeck
    ../../services/monero-miner
    # Fleet availability: local history (tuptime) + Zabbix agent
    # toward the server that lives on the VPS, over the tailnet.
    ../../services/tuptime
    ../../services/zabbix/agent.nix
    # ygg-mesh private network (Yggdrasil via Tor + direct LAN link), members:
    # tower, anywhere, deck. See services/ygg-mesh/default.nix.
    ../../services/ygg-mesh
    # headscale mesh: tailscale node (controller on the anywhere VPS, cf
    # services/headscale and services/tailscale).
    ../../services/tailscale
    # Trust in the tailnet's internal CA: without it, the short names of the
    # tower proxy (`https://vault`, `https://mesh`) fail with
    # "unable to get local issuer certificate". The certificate comes from sops
    # (secrets/intra-ca-certs.yml) and is installed at activation.
    ../../modules/nixos/intra-ca-trust.nix
    # Windmill worker: takes jobs from tower's windmill database via the
    # tailnet (Postgres 100.64.0.3:5432, windmill role in scram). No port
    # open here, no local state: the deck can sleep, the job is
    # replayed by Windmill on return.
    ../../services/windmill
    ../../modules/nixos/panel-idle-off
    ./switch-emu.nix

    ./brawl-stars.nix

    # Sound-encrypted shell server (datap, AFSK modem) + fake JBL headset
    # identity. The datap module provides the `datap up` user service;
    # bt-sink sets the Bluetooth alias/class. See the services.datap/btSink
    # block below (including the radio conflict with the winvm).
    inputs.datap.nixosModules.default
    ../../modules/nixos/bt-sink

    # Windows 11 test VM (same module as the laptop, see the block at the
    # bottom of this file): `winvm` launcher + declared guest content.
    ../../modules/nixos/winvm
  ];

  my.chromiumHermesPolicies.enable = true;

  # Guard against a stale deck checkout silently producing a tail-less
  # generation: on 2026-12-15 generations built from the deck's own
  # /home/marc/git/nixos clone (2026-10-11, deck profile predating the
  # tailscale import) won the boot default, so after the next reboot
  # there was no tailscaled unit at all and the deck vanished from the
  # mesh. If services/tailscale is ever dropped from the imports above,
  # fail the eval instead of shipping a deck with no tailnet node.
  assertions = [
    {
      assertion = config.services.tailscale.enable;
      message = "deck must join the tailnet: the services/tailscale import is missing or disabled in profiles/deck";
    }
  ];

  # marc's home profile is standalone on this host (HM=marc@deck just home),
  # so `nixos-rebuild switch` never reaches it: install the browser itself
  # system-wide instead. Same core as the macOS side.
  my.chromiumHermesPolicies.browser.enable = true;

  services.windmillFleet = {
    enable = true;
    role = "worker";
    dbHost = "100.64.0.3";
    workerGroup = "deck";
    workers = 2;
    baseUrl = "https://windmill.marcpartensky.com";
  };

  jovian.devices.steamdeck = {
    enable = true;
    enableVendorDrivers = false; # the Valve Mesa build crashed, we stay on upstream Mesa
    autoUpdate = true; # BIOS + controller firmware at boot, like SteamOS
    enableGyroDsuService = true; # gyroscope for emulators (Cemu, Dolphin)
  };

  jovian.decky-loader.enable = false;

  services.desktopManager.plasma6.enable = true;
  jovian.steam.desktopSession = lib.mkForce "plasma";

  environment.systemPackages = with pkgs; [
    hermesDeckSpace
    home-manager
    just
    git
    neovim
    htop
    neovim
    # exFAT tools for microSD cards. qemu/OVMF for the Windows VM come from
    # the winvm module below (services.winvm), not from here.
    exfatprogs
    (makeDesktopItem {
      name = "return-to-gaming-mode";
      desktopName = "Return to Gaming Mode";
      exec = "steamos-session-select gamescope";
      icon = "steam";
      categories = ["Game"];
    })
  ];

  time.timeZone = "America/New_York";

  security.rtkit.enable = true; # was provided by your bluetooth module

  boot.loader.systemd-boot = {
    enable = true;
    configurationLimit = 5;
  };
  boot.loader.efi.canTouchEfiVariables = true;

  # Compressed swap in RAM (same as tower): the deck profile had no swap at
  # all (single ext4 root, no swapDevices), so a parallel cargo build hit the
  # OOM killer as soon as rustc outgrew the ~14 GB usable (16 GB unified minus
  # the GPU reservation). 25% of RAM as zstd zram, top priority, is the
  # overflow valve for hermes-rust builds, not extra working memory.
  zramSwap = {
    enable = true;
    memoryPercent = 25;
    algorithm = "zstd";
    priority = 110;
  };

  nix.settings.experimental-features = ["nix-command" "flakes"];
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };

  nixpkgs.config.allowUnfree = true;
  sops.defaultSopsFile = ../../secrets/common.yml;

  sops.secrets."monero/wallet" = {
    # Single home for the miner's secrets: the wallet address was stored
    # byte-identical in secrets/monero.yml (tower) and secrets/monero-deck.yml
    # (deck only). monero.yml now carries the deck's age keys (*deck and
    # *deck-host, the one headscale.yml proves the deck actually holds), so
    # both hosts read the same file and monero-deck.yml is gone.
    sopsFile = ../../secrets/monero.yml;
    key = "wallet";
    owner = "root";
    mode = "0400";
  };
  sops.secrets."monero/nextcloud-user" = {
    sopsFile = ../../secrets/common.yml;
    key = "nextcloud_user";
    owner = "root";
    mode = "0400";
  };
  sops.secrets."monero/nextcloud-password" = {
    sopsFile = ../../secrets/common.yml;
    key = "nextcloud_password";
    owner = "root";
    mode = "0400";
  };

  programs.zsh.enable = true; # required by users.nix
  services.openssh.enable = true;
  services.automatic-timezoned.enable = false;

  # --- Dedicated account for the hermes agent (tower) ---
  # Deck does NOT import services/hermes (no chat bot here): the
  # system account is therefore declared by hand. Direct shell access (et-session +
  # zellij, cf services/eternal-terminal already imported above) + sudo
  # NOPASSWD nixos-rebuild to be able to build on site.
  # Mac key for marc: `ssh deck` from the Mac goes through rack
  # (ProxyJump), the final authentication is end-to-end with the
  # Mac key. The RSA key from users.nix remains valid.
  users.users.marc.openssh.authorizedKeys.keys = lib.mkAfter [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMdX5m7b8xWL/9ZUeFRxahB4YY0v2rAV5CCFv8xTOlUh marc@Air-de-Marc"
    # `ssh deck-win` jumps through this account (ProxyJump). These keys can only
    # open the VM's sshd on the loopback: no shell, no other forward.
    ''restrict,port-forwarding,permitopen="127.0.0.1:2222" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBImkzZ1B3q4xKNacgTfEo4hxnWUFgKvCS3R6TaWt2+b marc@laptop''
    ''restrict,port-forwarding,permitopen="127.0.0.1:2222" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAkrh5qlOm1ywCaAHzZujK9G4S5ivoUt0lmqU1j+ktUb marc@tower''
    ''restrict,port-forwarding,permitopen="127.0.0.1:2222" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDdrAhHKojj73YJSq4J9rCi2EgaYV+aW5undhH50p45p marc@deck''
  ];

  users.groups.hermes = {};
  users.users.hermes = {
    isSystemUser = true;
    group = "hermes";
    home = "/var/lib/hermes";
    createHome = true;
    shell = pkgs.zsh;
    # Lets the agent read `journalctl -u <service>` on the Deck.
    extraGroups = [ "systemd-journal" ];
    # KF3hu = hermes@tower (rebuild/diagnostic from tower or the LAN).
    # MTNk2 = hermes@laptop (the laptop agent can also reach the Deck).
    # gpwx  = root@anywhere (the VPS reaches the Deck via the wg1 tunnel -> tower,
    #         once tower is LAN router).
    # MdX5  = marc@Air-de-Marc (the Mac, for `ssh deck` via ProxyJump rack).
    # nix-builder@tower = tower nix-daemon key pair: the Deck serves as a
    #         remote builder (nix.buildMachines of profiles/tower + load-based
    #         selection in modules/nixos/nixos-rebuild-gated).
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKF3huPUXHP6P6SBXHHw9k7HGh6Cs8ntoRk2pnqrG2Hc hermes@tower"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMTNk2eJYoD87QP/Ajg6iCX/EwYCjVVvoTfTAFqh2qnW hermes@laptop"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAc2f6U09CWD2yQNcyGz6Pz9EN3aJzvdCvr7FrSSgpwx root@anywhere"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMdX5m7b8xWL/9ZUeFRxahB4YY0v2rAV5CCFv8xTOlUh marc@Air-de-Marc"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIItlIA6k7s5q58FQBvof2aJ5ZljvA2vhhhRJqap6uVCb nix-builder@tower"
    ];
  };

  # The Deck is a remote builder of tower: tower's daemon connects to it as
  # hermes and asks it to compile. Without hermes in trusted-users, the Deck
  # refuses to serve the results (nix store ping -> Trusted: 0, observed on
  # 25/11/2026). Same rule as profiles/common for the laptop.
  nix.settings.trusted-users = [ "root" "hermes" ];

  # The agent may run the fixed disk-maintenance script above as root, and
  # nothing else: the script lives in the store (root-owned, read-only) and
  # accepts only its two declared subcommands.
  security.sudo.extraRules = [
    {
      users = [ "hermes" ];
      commands = [
        {
          command = "/run/current-system/sw/bin/hermes-deck-space";
          options = [ "NOPASSWD" ];
        }
        {
          command = "/nix/store/*-hermes-deck-space/bin/hermes-deck-space";
          options = [ "NOPASSWD" ];
        }
      ];
    }
  ];

  # hermes no longer has nixos-rebuild directly: the nixos-rebuild-gated module sets
  # the wrapper that refuses --impure and serializes rebuilds (import below,
  # at the top of this file).

  systemd.sleep.settings.Sleep = {
    AllowSuspend = false;
    AllowHibernation = false; # also cuts hybrid-sleep and suspend-then-hibernate
  };

  # The roommate's complaint: the panel stayed lit for days. Steam's own
  # "Turn off screen after" only dims the backlight to ~3 % under gamescope, so
  # the deck cuts the backlight itself after 5 min without input (keyboard or
  # gamepad) and brings it back at the first input. No suspend: the machine keeps
  # building and mining. Cf modules/nixos/panel-idle-off.
  services.panelIdleOff = {
    enable = true;
    idleSeconds = 300;
  };

  # ========================================================================
  # MATRIX CONDUIT (replaces Synapse on tower)
  # ========================================================================
  services.matrix-conduit = {
    enable = true;
    settings = {
      global = {
        server_name = "matrix.marcpartensky.com";
        address = "127.0.0.1"; # IPv6 is disabled on the Deck, default ::1 breaks conduit
        database_backend = "rocksdb";
        port = 6167;
        allow_registration = false;
        allow_federation = true;
        trusted_servers = [ "matrix.org" ];
        max_request_size = 20000000;
      };
      federation = {
        port = 8448;
      };
    };
  };

  # ========================================================================
  # NGINX REVERSE PROXY FOR MATRIX
  # ========================================================================
  services.nginx-matrix = {
    enable = true;
    domain = "matrix.marcpartensky.com";
    upstream_host = "127.0.0.1";
    upstream_port = 6167;
    federation_port = 8448;
    listen_port = 8008;
    acme = false; # TLS terminated by Pangolin on VPS
  };

  programs.steam.config = {
    enable = true;

    # AppID = the number in the store URL, e.g. store.steampowered.com/app/1091500
    apps."1091500".compatTool = pkgs.proton-ge-bin;

    nonSteamApps = {
      "Dolphin".target = pkgs.dolphin-emu;
      "Ryubing".target = pkgs.ryubing;
      "Eden".target = pkgs.eden;
      # capi (the superapp shell) and with it miam: a browser tile, not a native
      # port. See the `let` at the top of this file for the profile split.
      "capi".target = capiBrowser;
      # The "Mario Kart 8 Deluxe" tile lives in switch-emu.nix: it goes
      # through the mk8dx script, which picks the dump present in ~/Games/switch.
    };
  };

  systemd.timers.deck-wake-downloads = {
    wantedBy = ["timers.target"];
    timerConfig = {
      OnCalendar = "*-*-* 01:55:00";
      WakeSystem = true; # wakes from sleep via the RTC clock
    };
  };

  # coreutils' `sleep` does not accept a compound duration like "5h35m" (a
  # single unit per argument, but several arguments are added): the
  # form "5h35m" failed with "invalid time interval" and the unit failed on
  # each trigger. 5h35m = 20100 s.
  #
  # Only the `sleep` inhibit is kept: the `idle` one asked logind to keep the
  # DISPLAY awake, which contradicts the panel blanking below (a download does
  # not need a lit screen). Downloads still get their five hours.
  systemd.services.deck-wake-downloads.serviceConfig.ExecStart = "${pkgs.systemd}/bin/systemd-inhibit --what=sleep --why='Steam downloads' ${pkgs.coreutils}/bin/sleep 20100";

  # home.file.${config.gtk.gtk2.configLocation}.force = true;
  # xdg.configFile = {
  #   "gtk-3.0/settings.ini".force = true;
  #   "gtk-4.0/settings.ini".force = true;
  #   "gtk-4.0/gtk.css".force = true;
  # };

  # Monero mining (RandomX, CPU only) removed on 30/11/2026 (marc: "retire tout
  # le xmrig, je veux plus m'en servir"). The block is kept for reference only:
  # with `enable = false` the module defines nothing, so the miner, its
  # scheduler, its thermal guard AND the 80% battery charge ceiling are all
  # gone from the deck. Re-enable by flipping this one flag.
  services.monero-miner = {
    enable = false;
    walletFile = config.sops.secrets."monero/wallet".path;
    pool = "gulf.moneroocean.stream:10008";
    tls = false;
    threads = 6;
    cpuQuota = 600;
    rigId = "steamdeck";
    chargeLimit = 80;
    thermalGuard.enable = true;
    thermalGuard.maxTemperature = 88;
    thermalGuard.resumeTemperature = 84;
    schedule.enable = true;
    calendar.enable = true;
    calendar.userFile = config.sops.secrets."monero/nextcloud-user".path;
    calendar.passwordFile = config.sops.secrets."monero/nextcloud-password".path;
    calendar.calendars = [ "sg" ];
  };

  # Local LLM/VLM inference on the RDNA2 GPU (Van Gogh, RADV). The deck is the
  # only always-on machine with a GPU and it never suspends (services.panelIdleOff
  # blanks the panel instead of sleeping), so it hosts the vision models: the
  # winnie ingest points its OLLAMA_URL here.
  # `ollama-vulkan` is the nixpkgs build with the Vulkan backend (no CUDA/ROCm),
  # and `OLLAMA_IGPU_ENABLE` is mandatory: ollama drops integrated GPUs unless it
  # is set, which is exactly what happened before this option existed (the server
  # only ever listed the CPU as an inference device).
  # Measured on qwen3-vl:4b (1043 image tokens, 183 generated): 86 tok/s prefill
  # and 22 tok/s decode, against 4.7 and 3.3 tok/s on tower's CPU.
  services.ollama = {
    enable = true;
    package = pkgs.ollama-vulkan;
    host = "0.0.0.0";
    port = 11434;
    loadModels = [ "qwen3-vl:4b" ];
    environmentVariables.OLLAMA_IGPU_ENABLE = "1";
  };

  # Ollama has no authentication: this port is open on the LAN and the tailnet
  # only, which is how the other deck services are exposed.
  networking.firewall.allowedTCPPorts = [ 11434 ];

# Sunshine host: stream what the Deck renders (gamescope session, Steam UI
# and games) to the Mac over the tailnet. Same shape as the laptop
# (hosts/laptop/gaming.nix): capSysAdmin for the DRM/KMS capture of the
# gamescope output, VAAPI encode on the AMD APU selected automatically.
# No cmd: the "Desktop" entry captures the session as-is, Steam included.
services.sunshine = {
  enable = true;
  capSysAdmin = true;
  settings = {
    sunshine_name = "deck";
    # Force VAAPI on the AMD APU: the Vulkan HEVC encoder (RADV VANGOGH)
    # emits an invalid bitstream (client: "Error parsing NAL unit #4"),
    # proven by an end-to-end Moonlight stream test.
    encoder = "vaapi";
    # HEVC VAAPI stalls the session (control ping timeout ~15 s in, session
    # slot wedged BUSY afterwards) while H.264 VAAPI holds a full 45 s
    # end-to-end Moonlight stream: advertise H.264 only.
    hevc_mode = 1;
    # The pairing PIN is typed in the web UI (47990): reachable from the Mac
    # over the tailnet, which is not "lan" for Sunshine's origin check.
    origin_web_ui_allowed = "wan";
  };
  applications.apps = [
    {name = "Desktop";}
  ];
};

# Sunshine ports, tailnet only: base port 47989 plus the offsets the module
# itself uses (TCP -5, 0, 1, 21 and UDP 9, 10, 11, 13, 21).
# Avahi stays on tailscale0 too: advertised on the LAN, Moonlight on the Mac
# resolves the deck hostname to its LAN address, which the tailscale0-only
# rules above then drop.
services.avahi.interfaces = [ "tailscale0" ];

# No WiFi doze while streaming: with powersave on, the brcmfmac radio sleeps
# through beacons (20k missed) and the tailnet RTT spikes to ~300 ms, which
# drops audio blocks and times out Sunshine's control stream within seconds.
networking.networkmanager.wifi.powersave = false;

networking.firewall.interfaces.tailscale0.allowedTCPPorts = [47984 47989 47990 48010];
networking.firewall.interfaces.tailscale0.allowedUDPPorts = [47998 47999 48000 48002 48010];


  # ========================================================================
  # WINDOWS GUEST (btsh node): Bluetooth passthrough for qemu
  # ========================================================================
  # The guest runs on the Deck to own the radio: the Deck's Bluetooth chip
  # is a USB device (AzureWave 13d3:3553), so qemu hands it to the guest with
  # usb-host and the guest does the BLE work itself, next to the hub.
  # The host loses hci0 while the VM runs: that is the passthrough working,
  # not a Bluetooth outage.
  #
  # The image lives locally now (/var/lib/hermes/vms/win11.qcow2, the module
  # default): the microSD stays dead, but the old constraints are gone -
  # the NVMe measured 171 GB free (2026-12-18) against a 21 GB real image
  # (48 GB virtual), where the ad-hoc NBD-from-laptop launcher
  # (/var/lib/hermes/vm/winvm.sh) was written when the NVMe had 8 GB free.
  # Same declaration as the laptop (profiles/laptop/configuration.nix):
  # services.winvm below, guest content pushed by winvm-provision's timer.
  systemd.services."bt-passthrough" = {
    description = "Give hermes write access to the Bluetooth USB radio for qemu";
    wantedBy = [ "multi-user.target" ];
    after = [ "bluetooth.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "bt-passthrough" ''
        set -eu
        for d in /sys/bus/usb/devices/*; do
          [ -r "$d/idVendor" ] || continue
          [ "$(cat "$d/idVendor")" = 13d3 ] || continue
          [ "$(cat "$d/idProduct")" = 3553 ] || continue
          bus=$(cat "$d/busnum")
          num=$(cat "$d/devnum")
          ${pkgs.coreutils}/bin/chmod 0666 \
            "/dev/bus/usb/$(printf '%03d' "$bus")/$(printf '%03d' "$num")" || true
        done
      '';
    };
  };

  # Same rule for the device probed after boot (USB re-enumeration, resume):
  # mode 0666 on the radio so qemu's usb-host can open it.
  services.udev.extraRules = ''
    SUBSYSTEM=="usb", ATTR{idVendor}=="13d3", ATTR{idProduct}=="3553", MODE="0666"
  '';

  # /var/lib/hermes/.ssh on the Deck is root:root 0700 (measured 2026-12-18):
  # hermes cannot read its own keypair there, so winvm-provision (User=hermes,
  # below) could never ssh to the guest. Activation runs as root at every
  # switch and hands the directory and the files in it back to hermes.
  # Same treatment for /var/lib/hermes/.hermes itself (root-owned on the
  # Deck): it must be writable by hermes to hold the tailnet preauth key
  # file the guest module reads. The directory only, never recursive.
  system.activationScripts.hermesSshDir = lib.stringAfter ["users"] ''
    mkdir -p /var/lib/hermes/.ssh
    chown hermes:hermes /var/lib/hermes/.ssh
    chmod 0700 /var/lib/hermes/.ssh
    find /var/lib/hermes/.ssh -maxdepth 1 -type f -exec chown hermes:hermes {} + 2>/dev/null || true
    chown hermes:hermes /var/lib/hermes/.hermes
  '';

  # The VM itself: same shape as the laptop profile (5120 MiB / 4 vCPU, same
  # guest accounts and keys), adapted to this host:
  #   - usbDevices: the Deck radio (13d3:3553) IS passed through, unlike the
  #     laptop where the host keeps its radio. The udev rule above (0666)
  #     is what lets a hermes-run qemu open it; the module's uaccess tag
  #     alone would only grant the seat user (marc).
  #   - display = "none": agent-driven headless, like the laptop's current
  #     run and the Deck's previous ad-hoc run. No GTK window to steal the
  #     gamescope/Plasma session.
  #   - audio endpoints via a silent audiodev (intel-hda): enough for the
  #     guest's internal SCO routing, same as the laptop's BT run.
  #   - guest.authorizedKeys mirrors the laptop list plus hermes@deck
  #     (keypair generated on the Deck after the .ssh fix above; it did not
  #     exist before, the directory was empty). The guest does not know the
  #     Deck key yet: it gets pushed in once from tower (whose key is
  #     already in the guest, the bootstrap host), then the Deck-local
  #     timer converges on this exact list. Until the push, the timer
  #     no-ops with --if-up. The disk, OVMF_VARS and the two secret files
  #     (admin password, tailnet preauth key) are copied from the laptop,
  #     never declared here.
  services.winvm = {
    enable = true;
    memory = 5120;
    cpus = 4;
    display = "none";
    usbDevices = [{vendorId = "13d3"; productId = "3553";}];
    extraQemuArgs = [
      "-audiodev" "none,id=audio1"
      "-device" "intel-hda,id=audio1"
      "-device" "hda-duplex,id=audio1-0,bus=audio1.0,audiodev=audio1"
    ];

    guest = {
      enable = true;
      authorizedKeys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJ/WrL39Q4ZBLiQTwBkG2RYX96d91TRfvsIFG1usbKx2 hermes@deck"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKF3huPUXHP6P6SBXHHw9k7HGh6Cs8ntoRk2pnqrG2Hc hermes@tower hermes@tower winvm"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMTNk2eJYoD87QP/Ajg6iCX/EwYCjVVvoTfTAFqh2qnW hermes@laptop"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMdX5m7b8xWL/9ZUeFRxahB4YY0v2rAV5CCFv8xTOlUh marc@Air-de-Marc"
      ];
      shellUser = "marc";
      shellUserKeys = [
      # One key per main machine of the tailnet, so `ssh deck-win`
      # (modules/home/ssh) works the same from laptop, tower, deck and Mac.
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBImkzZ1B3q4xKNacgTfEo4hxnWUFgKvCS3R6TaWt2+b marc@laptop"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAkrh5qlOm1ywCaAHzZujK9G4S5ivoUt0lmqU1j+ktUb marc@tower"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDdrAhHKojj73YJSq4J9rCi2EgaYV+aW5undhH50p45p marc@deck"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMdX5m7b8xWL/9ZUeFRxahB4YY0v2rAV5CCFv8xTOlUh marc@Air-de-Marc"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKF3huPUXHP6P6SBXHHw9k7HGh6Cs8ntoRk2pnqrG2Hc hermes@tower hermes@tower winvm"
        # marc@deck's own key (the one in /home/marc/.ssh on this host), so
        # `ssh winvmdeck` from a marc shell on the Deck authenticates as the
        # guest's standard user. Without it the timer rewrote this file to
        # the two keys above and a Deck-local login was refused.
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAkrh5qlOm1ywCaAHzZujK9G4S5ivoUt0lmqU1j+ktUb marc@deck"
      ];
    };
  };

  # ========================================================================
  # DATAP : serveur shell chiffre par le son (meme principe que tower)
  # ========================================================================
  # `datap up` tourne en service UTILISATEUR (la shell distante a TES droits,
  # pas ceux de root). datap lie lui-meme le noeud SCO PipeWire du pair
  # connecte (vu sur tower : datap-out -> bluez_output du pair). Les cles de
  # confiance = sortie de `datap id` sur les machines autorisees a se
  # connecter ici (tower et laptop ; ajoute marc@mac si besoin).
  services.datap = {
    enable = true;
    trustedKeys = [
      "ce2bb63b9799dcbd9b90f0bb521b6d7ae1199d3a08e3b4a6a5a011730de94c20" # datap id @ tower
      "15bb896133ca200f4bf4bb7d6bf5293f33a7482ffddb98fa3639c07701588172" # datap id @ laptop
    ];
  };

  # Identite de faux casque Bluetooth : un AUTRE modele JBL REEL que tower
  # ("JBL Tune Buds 3"). Ici "JBL Live Buds 3" (modele 2024 existant,
  # https://ca.jbl.com/en_CA/LIVEBUDS3.html).
  #
  # Adresse MAC JBL valide, si tu veux l'usurpation : 9C:64:5E:2A:6B:D1
  #   - OUI 9C:64:5E = Harman Consumer Group (registre IEEE ; c'est aussi le
  #     prefixe du vrai controleur de tower 9C:64:5E:FD:0E:16).
  #   - premier octet 9C = 1001 1100 : bit I/G=0 (unicast), bit U/L=0 (UAA),
  #     donc adresse de materiel valide ; suffixe distinct de tower.
  # Appliquee via le secret sops bose_btsh_mac ci-dessous (chiffre aux cles
  # de deck) : `bt-sink on` pose l'adresse avec btmgmt public-addr. Retire la
  # ligne sops.secrets pour revenir a l'adresse propre de deck.
  #  - hfpModem.enable = false : le hub btsh (python -m btsh.hfpip_server)
  #    n'existe pas sur deck ; datap 3.x prend le SCO directement.
  #  - autostart = false : bt-sink ne saisit JAMAIS hci0 au boot. Important,
  #    car la radio BT du Deck (USB 13d3:3553) est passee a la winvm par qemu
  #    (services.winvm, usbDevices) : l'hote n'a hci0 QUE winvm arretee. On
  #    active donc le faux casque a la demande avec `sudo bt-sink-root on`,
  #    winvm stoppee. (Cf. le bloc winvm plus bas.)
  sops.secrets.bose_btsh_mac.sopsFile = ../../secrets/bose-btsh-deck.yml;

  services.btSink = {
    enable = true;
    alias = "JBL Live Buds 3";
    class = "0x240404"; # earbuds / wearable headset
    hfpModem.enable = false;
    autostart = false;
  };

  networking.hostName = "deck";
  system.stateVersion = "26.05";
}
