{
  lib,
  pkgs,
  inputs,
  config,
  ...
}: let
  # WireGuard client to the VPS (see the WIREGUARD CLIENT section at the bottom).
  wgClientEnable = true;

  # KasmVNC on-demand (see the KASMVNC ON-DEMAND section): the Sablier door is
  # written as raw unit text, because nixpkgs' `systemd.services` cannot express
  # the [X-Sablier] section (details in the section below), so its commands are
  # named scripts here.
  kasmDoorStart = pkgs.writeShellScript "kasmvnc-sablier-start" ''
    set -eu
    # reset-failed first: after start-limit-hit (leftover X lock, crash loop)
    # the user unit stays "failed" and a plain start is refused.
    ${pkgs.systemd}/bin/systemctl --user -M ${config.services.kasmvnc.user}@.host reset-failed kasmvnc.service >/dev/null 2>&1 || true
    ${pkgs.systemd}/bin/systemctl --user -M ${config.services.kasmvnc.user}@.host start kasmvnc.service
    # KasmVNC is Type=simple: start returns before Xkasmvnc binds the port. The
    # TLS port answering IS the readiness signal (measured: 200 on / as soon as
    # the server is up, 000 before).
    for _ in $(${pkgs.coreutils}/bin/seq 1 90); do
      if ${pkgs.curl}/bin/curl -skf -o /dev/null --max-time 2 https://127.0.0.1:${toString config.services.kasmvnc.port}/; then
        exit 0
      fi
      ${pkgs.coreutils}/bin/sleep 1
    done
    echo "kasmvnc: port ${toString config.services.kasmvnc.port} did not answer within 90s" >&2
    exit 1
  '';

  kasmDoorStop = pkgs.writeShellScript "kasmvnc-sablier-stop" ''
    set -eu
    # No reset-failed here, the next ExecStart does it. Stopping the user unit
    # closes Plasma with the X server.
    ${pkgs.systemd}/bin/systemctl --user -M ${config.services.kasmvnc.user}@.host stop kasmvnc.service
  '';

  # Screen of Hugues's Windows PC inside the Kasm desktop.
  #
  # His PC (HUGUES, Windows 11) runs TightVNC in APPLICATION mode inside its
  # interactive session 1, which is the only mode that mirrors the CONSOLE:
  # service mode captures session 0 and hands out a black framebuffer, and RDP
  # would disconnect him (single-session client Windows) on top of needing his
  # password. Its RFB server listens on 127.0.0.1:5900 only; tower reaches it
  # through the ssh tunnel `hugues-vnc-tunnel` (services/hermes), which exposes
  # it as 127.0.0.1:15900 here.
  #
  # The viewer is started by KasmVNC's xstartup prelude (same reason as
  # chrome-cdp: an XDG autostart entry never runs when the desktop is started
  # by the Sablier door). Plasma starts first, the viewer opens after 10 s as a
  # normal 1200x700 WINDOW: fullscreen sat on top of Plasma and ate every click,
  # which made the desktop unusable. F8 -> Full screen when the big picture is
  # wanted, F8 -> Exit viewer to drop the mirror.
  # READ-ONLY on purpose: looking at his screen must never move his mouse.
  # VNC mirrors shown inside the Kasm desktop: one window per device, each fed
  # by its own loopback ssh forward (services/hermes/default.nix) so a device
  # never exposes its RFB server. Adding a device = one more startMirror line.
  #
  # Layout on the fixed 1920x1080 desktop (desktop.allow_resize is false, so the
  # geometry never moves under the windows): Hugues on the left, laptop on the
  # right. NO -FullScreen anywhere: a fullscreen viewer sits on top of Plasma and
  # eats every click, marc's desktop becomes unusable (measured the hard way).
  huguesViewerPrelude = ''
    # $1 tag for the log, $2 loopback port, $3 window geometry, $4.. vncviewer
    # arguments of that device (password file, security type, ViewOnly).
    startMirror() {
      tag="$1"; port="$2"; geom="$3"; shift 3
      log="$HOME/.cache/hermes-vnc-$tag.log"
      # A window the USER closed stays closed: relaunch only while the tunnel
      # itself is down, which is exactly the case where the window was useless
      # (measured 06/12/2026: Hugues's PC slept, the viewer exited and the
      # mirror never came back until the desktop was restarted).
      while :; do
        ${pkgs.tigervnc}/bin/vncviewer "$@" -Shared -geometry "$geom" "127.0.0.1::$port" >> "$log" 2>&1
        echo "$(date -Is) viewer exited rc=$?" >> "$log"
        # Stay closed only when the source is still reachable (tunnel listening
        # AND the RFB server answers through it): that is a window marc closed on
        # purpose. If the forward or the server behind it is gone, the window was
        # dead anyway, so relaunch until the device comes back.
        if ${pkgs.iproute2}/bin/ss -ltn 2>/dev/null | grep -q "127.0.0.1:$port" \
          && timeout 3 ${pkgs.bash}/bin/bash -c ": > /dev/tcp/127.0.0.1/$port" 2>/dev/null; then
          echo "$(date -Is) source reachable, leaving the window closed" >> "$log"
          break
        fi
        sleep 15
      done
    }
    # Hugues's Windows PC: TightVNC in application mode, -ViewOnly on purpose
    # (looking at his screen must never move his mouse). Password file obfuscated
    # by vncpasswd, the plain secret never reaches a command line.
    (
      sleep 10
      pass="''${XDG_RUNTIME_DIR:-/tmp}/hugues-vnc.passwd"
      if [ -r /run/secrets/hugues-vnc ]; then
        ( umask 077; ${pkgs.tigervnc}/bin/vncpasswd -f < /run/secrets/hugues-vnc > "$pass" )
        startMirror hugues 15900 1120x630+20+20 \
          -passwd "$pass" -SecurityTypes VncAuth -ViewOnly
      else
        echo "$(date -Is) secret /run/secrets/hugues-vnc unreadable" \
          >> "$HOME/.cache/hermes-vnc-hugues.log"
      fi
    ) &
    # The laptop: wayvnc on its niri session, no auth (loopback forward only).
    # Interactive on purpose, it is marc's own machine and llama-swap lives there.
    (
      sleep 12
      startMirror laptop 15901 740x420+1160+20 -SecurityTypes None
    ) &
    # Diagnostic hook: if /tmp/hermes-kasm-proof exists when the session starts,
    # a full screenshot of the X display lands in /tmp/kasm-hugues-proof.png
    # (spectacle ships with this desktop, nothing to add).
    (
      if [ -e /tmp/hermes-kasm-proof ]; then
        sleep 25
        ${pkgs.kdePackages.spectacle}/bin/spectacle -b -n -f -o /tmp/kasm-hugues-proof.png
        sleep 2
        chmod 644 /tmp/kasm-hugues-proof.png 2>/dev/null
      fi
    ) &
  '';
in {

  # tower routes the phone's traffic to the internet (exit node) and announces the LAN
  # at home, to reproduce the behavior of the WireGuard tunnel. The output of the
  # VPS is still preferable for throughput (cf. meshTailscale on anywhere).
  meshTailscale = {
    advertiseExitNode = true;
    advertiseRoutes = [ "192.168.1.0/24" ];
  };

  # Offload builds to the laptop and the deck. Tower is the interactive machine:
  # a compiler must never run here. Two levels, both declarative:
  #
  #  - `nix.buildMachines` (below): what the DAEMON uses, so any
  #    `nix build` (Justfile, scripts, nix-shell, nixos-rebuild without --builders).
  #    Both machines are there: Nix spreads the derivations over those that have
  #    a free slot.
  #  - nix-builders-pick (modules/nixos/nixos-rebuild-gated/builders-pick.sh) :
  #    probes laptop and deck (headroom = nproc - load1, available RAM) and yields
  #    the `--builders` value. The nixos-rebuild-gated wrapper injects it on each
  #    switch and the Justfile `build` uses it: the saturated machine is excluded,
  #    jobs go to the least loaded one.
  #
  # The key /var/lib/hermes/.ssh/nix-builder is the hermes@tower -> builders pair.
  # The daemon (root) does NOT receive sshKey via ssh: the identity is therefore set in
  # root's ssh config (users/root/home.nix). On the builders side it must be
  # authorized DECLARATIVELY (services/hermes/default.nix for the laptop,
  # profiles/deck for the deck): in ~/.ssh/authorized_keys sshd StrictModes
  # ignored it when the home is group-writable (laptop in 2770 -> Permission
  # denied silently, observed on 2026-11-25).
  nix.distributedBuilds = true;

  # Same policy as the deck and the VPS: a weekly GC that keeps two weeks of
  # rollbacks. Without it the store reached 825 system generations and 460G of
  # the pool, the root filesystem crossed kubelet's 10% free and k3s evicted
  # every pod (DiskPressure), which is how the whole grid went dark at once.
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };
  nix.optimise.automatic = true;

  nix.buildMachines = [
    {
      hostName = "laptop";
      system = "x86_64-linux";
      maxJobs = 4;
      protocol = "ssh-ng";
      sshUser = "hermes";
      sshKey = "/var/lib/hermes/.ssh/nix-builder";
      supportedFeatures = [ "big-parallel" "benchmark" "nixos-test" ];
    }
    {
      # Deck: 8 cores, but it is marc's console (jovian/steam) -> 3 jobs.
      hostName = "deck";
      system = "x86_64-linux";
      maxJobs = 3;
      protocol = "ssh-ng";
      sshUser = "hermes";
      sshKey = "/var/lib/hermes/.ssh/nix-builder";
      supportedFeatures = [ "big-parallel" "benchmark" "nixos-test" ];
    }
  ];

  # AdGuard canNOT listen on 0.0.0.0 (aardvark-dns of the podman networks
  # already holds port 53 of the 10.88/10.89 gateways): we give the mesh address
  # in addition to loopback, otherwise the resolver stays dead for the whole tailnet.
  services.dnsFilter.bindHosts = [ "127.0.0.1" "100.64.0.3" ];
  # Blocklists and short-name rewrites live in services/adguard/tailnet.nix,
  # shared with the VPS instance so both resolvers answer identically (the
  # client races them and keeps the first answer).

  # Rust desktop backend, see the hermes-rust-serve import below.
  services.hermes-rust-serve.enable = true;

  # Playerr (services/playerr): the "Radarr of games", headless on loopback
  # 8090, library in /srv/media/games. Tower only: the module is imported by
  # the ./services monolith below, and this flag is what turns it on.
  services.playerr.enable = true;

  imports = [
    # Shared tailnet DNS policy (blocklists + short names) for this AdGuard
    # instance and the one on the VPS.
    ../../services/adguard/tailnet.nix
    # Element Desktop (Matrix client), homeserver https://matrix (tailnet).
    # Palette of Hermes Desktop on the Mac: Catppuccin Mocha, mauve accent.
    ../../modules/nixos/element-desktop
    # Claude Desktop, twice: one app per account ("Claude" and "Claude 2").
    ../../modules/nixos/claude-desktop
    # Fake Bluetooth headset (HFP): `bt-sink on` presents tower as
    # "JBL Tune Buds 3" (alias + headset class + Harman address).
    ../../modules/nixos/bt-sink
    # Niri IPC bridge: hermes gets the compositor socket of marc's session
    # (bridge to /run/hermes-niri/niri.sock, see the module: no chmod of
    # /run/user/1000, which would expose the whole session).
    ../../modules/nixos/niri-ipc-bridge
    # hermes deploys marc's home-manager profile (niri) itself, without asking
    # him to run a command: sudo -u marc on the home-manager binary only, no
    # root, no graphical session needed (see the module for the rationale).
    ../../modules/nixos/hermes-marc-home
    # Single MCP server: one process for all the home servers, on
    # a loopback URL. Measurement: 8 real servers, 90 tools, 85 MB of RSS,
    # versus 133 processes and 1.7 GB with one process per session. Hermes
    # sessions can switch to it by pointing mcpServers at the URL; as long
    # as they do not, the old stdio wiring stays in place and nothing
    # breaks. See modules/nixos/mcp-host and mcp/main.py.
    ../../modules/nixos/mcp-host
    # Single Rust MCP host: owns the stdio servers once, one HTTP endpoint.
    # enable = false by default; takeover flips Hermes onto its URL.
    ../../modules/nixos/mcp-host-rs
    ../../hosts/tower/disko.nix
    ../../hosts/laptop/hardware-configuration.nix
    ../../modules/nixos/herdr
    # Stalwart MCP (JMAP to the VPS): tower only, hermes runs there.
    ../../services/stalwart-mcp
    # Discord bot (bridge to the Hermes API server): tower only, its
    # secret lives in secrets/tower.yml. Moved out of services/default.nix, where it
    # broke the build of any host importing ./services without this secret.
    ../../services/discord-bot
    # ../../services/gotify  # MOVED to anywhere (2026-11-20): the Gotify
    # server, its database and its Pangolin resource now live on the VPS.
    # Only the CONSUMERS remain here (gotify-matrix bridge below,
    # mesh-dashboard, gateway hook) that talk to
    # https://gotify.marcpartensky.com with their application tokens.
    # The bridge was imported ONLY by the services/default.nix aggregator, which this
    # profile does not import: the 21/11 00:21 generation therefore lost it (units
    # gotify-matrix-relay / gotify-pont-provision gone). Explicit import.
    ../../services/gotify-matrix
    # Crash-loop guard: a unit that keeps starting again and again while
    # burning CPU gets stopped and reported in the "Hermes" Matrix room.
    # Justified by 05/12/2026: podman-reactive-resume had restarted 39 times,
    # invisible in `systemctl --failed` because systemd's default start limit
    # (5 starts / 10 s) never fills when each attempt lasts ~20 s.
    ../../services/system-health-guard
    # Hermes voice bridge (8999) + Pangolin resource voice.marcpartensky.com.
    ../../services/hermes-voice
    # Guest Hermes agents (anna, yves): own OS user and HERMES_HOME each,
    # hermes serve on loopback behind nginx, mobile app only. Basic-auth
    # credentials in /var/lib/hermes/guests/<name>/mobile-serve.env.
    ../../services/hermes-guests
    # Hermes Rust desktop backend (hermes-serve) on loopback behind
    # hermes-rust.intra.marcpartensky.com (modules/intra-hosts.nix).
    ../../services/hermes-rust-serve
    # Aster (openally.ai): Android device control for Hermes through MCP.
    # The Node bridge stays on the tailnet (unauthenticated upstream API);
    # the phone connects to ws://<tailnet-ip>:5987.
    ../../services/aster
    # btsh-bose-hub (GATT server under a Bose/JBL LE identity) REMOVED
    # 20/12/2026: marc wants HFP, not GATT. Tower now presents itself as
    # a classic fake headset via services.btSink (see below): alias
    # "JBL Tune Buds 3", headset CoD, public address from the same
    # secrets/bose-btsh.yml applied by `bt-sink on`.
    ../../services/jupyterhub
    ../../services/monero-miner
    # Local Nix binary cache (atticd, disk storage): avoids recompiling
    # the home packages after a GC or a flake update, and feeds the cache
    # via the nix daemon's post-build-hook.
    ../../services/attic
    # Asynchronous prebuild of this host's configuration (eval + build ahead of
    # the switch), so `just nixos` only activates a system that is already
    # built. Pure eval, builds on the laptop/deck builder, never compiles here.
    ../../services/nixos-prebuild
    # Glances web (htop web, 61208) exposed at proc.marcpartensky.com.
    ../../services/glances
    # Immich (immich.marcpartensky.com, 2283): photos/videos interface of
    # the /home/marc/media/photos tree as a read-only external library.
    ../../services/immich
    # Single-page account UI of the instance (account.marcpartensky.com, 9182):
    # every OIDC client points its loginV2 there, so this one form + its
    # `zaccount_session` cookie answers for every app afterwards.
    ../../services/zitadel-account-ui
    # Every new active ZITADEL account receives the "basic" profile by itself.
    ../../services/basic-profile
    # single-node k3s, WITHOUT Rancher (2026-11-20): the Rancher chart, its
    # themed nginx front and its Pangolin resource were removed from
    # services/k3s/default.nix. Measurement before removal: 1.5 core continuously
    # for 10 control-plane pods that served no workload, plus
    # a kine datastore that failed to compact every 5 min. k3s stays
    # in place for the pods API; the datastore was recreated from scratch.
    ../../services/k3s
    ../../services/k3s-apps
    # Kubernetes UIs on the tailnet (Headlamp 4466, Radar 9280): phone clients
    # plus kubenav. Tailnet-only, kubeconfig-mounted, no in-cluster install.
    ../../services/k8s-ui
    # Internal tailnet TLS proxy: *.intra.marcpartensky.com on 9443,
    # Let's Encrypt wildcard certificate via DNS-01 (see the module).
    ../../services/traefik-intra
    # PhotoPrism was REMOVED (marc's choice, 2026-11-14): Immich stays.
    # The services/photoprism module still exists but is no longer imported;
    # its storage /var/lib/photoprism can be deleted.
    # Comparison of homelab dashboards (homer, homepage, glance, homarr):
    # each candidate on loopback, relayed by newt via a Pangolin
    # resource with SSO. See services/dashboards.
    ../../services/dashboards
    # Octo (octo.marcpartensky.com): OpenSubsonic proxy in front of Navidrome that
    # searches outside the library, plays an absent track as a YouTube preview and
    # downloads it on a core. Two podman containers. See services/octo.
    ../../services/octo
    # ygg-mesh private network (Yggdrasil via Tor + direct LAN link), members:
    # tower, anywhere, deck. See services/ygg-mesh/default.nix.
    ../../services/ygg-mesh
    # headscale mesh: tailscale node (controller on the VPS anywhere, cf
    # services/headscale and services/tailscale).
    ../../services/tailscale
    # Dashboard of the tailnet nodes (mesh.marcpartensky.com, Pangolin SSO;
    # http://100.64.0.3:9140 from the tailnet). Reads `tailscale status --json`.
    ../../services/mesh-dashboard
    # Health of SSH aliases and reverse tunnels (tunnel.marcpartensky.com,
    # Pangolin SSO): probes every 60 s from tower, page served on
    # loopback on 9144 and published by newt. See services/tunnel-health.
    ../../services/tunnel-health
    # marc's presence (Rust): Mac / phone / tower, location (home, office,
    # outside), inferred sleep, usage forecast and CPU RESERVATION (the
    # background job governor no longer loosens the caps when marc will
    # soon need the machine). Contract unchanged: devices.json.
    ../../services/presence
    # LLM usage dashboard (usage.marcpartensky.com, without Pangolin SSO):
    # balance and spend per model / provider / day. Everything lives in its own
    # repository (/home/marc/git/usage, Rust): this only imports the module.
    # It no longer reads the OpenRouter analytics as a primary source: it joins
    # what Hermes recorded (state.db + agent log) with the billing balances and
    # reprices the same work on the arbitrage candidates.
    inputs.usage.nixosModules.default
    # Spending tracking page (finance.marcpartensky.com, Pangolin SSO):
    # reads /var/lib/hermes/workspace/finance/dashboard.json, written every morning
    # by the cron "Daily finances recap" (Wise + Chase via SimpleFIN).
    ../../services/finance-dashboard
    # UCPA stays finder (ucpa.marcpartensky.com, Pangolin SSO):
    # all dated ski/snowboard sessions with price and spots, filtering
    # on the browser side (package, age, duration, price). Reuses the client of the
    # MCP server mcp/modules/ucpa.py.
    ../../services/ucpa-app
    # NYC events aggregator (event.marcpartensky.com, public): Meetup + Luma
    # swept into one list, all filters (date, time of day, radius around home
    # or office, source, price, headcount, theme, city) applied in the browser.
    ../../services/city-events
    # Deck <-> kanban bridge (deckbridge.marcpartensky.com, Pangolin SSO): a k3s
    # pod that keeps Nextcloud Deck board 2 in step with the Hermes kanban board
    # `todolist`. Imported from the app repo; nothing of it is in the closure.
    ../../services/deckbridge
    # Pangolin access board (role.marcpartensky.com, Admin only): people as
    # cards, roles as stacks, drag and drop; same data over MCP.
    ../../services/pangolin-access
    # Matrix client (chat.marcpartensky.com): Cinny, the upstream release bundle
    # served by nginx on loopback, pointed at the local Synapse. Public, no SSO:
    # the Matrix login is the auth and it is the only page a capi tile can frame.
    ../../services/cinny
    # TryNix (https://trynix, tailnet only): nixpkgs packages in a browser tab,
    # static files from the `trynix` input, served by nginx on loopback 9186.
    ../../services/trynix
    # Per-process CPU telemetry (atop 10 s + atop-peaks): tower only,
    # this is where builds and Hermes sessions compete for the CPU.
    ../../services/atop
    # Windmill: fleet server (UI/API + Postgres database `windmill`).
    # The workers run on deck / anywhere and take the jobs from the
    # same database via the tailnet. tower does NOT host a worker: it stays free.
    ../../services/windmill
    # The k3s app of the windmill server, tower only: services/windmill/default.nix
    # defines no k3sApps, because the worker hosts do not declare that option.
    ../../services/windmill/k3s.nix
    # Personal F-Droid repo (fdroid.marcpartensky.com): the release APKs of
    # marc's apps, addable in Droidify. See services/fdroid-repo.
    ../../services/fdroid-repo
    # 3D atlas of the infra (atlas.marcpartensky.com): separate project under
    # /var/lib/hermes/workspace/infra-atlas, imported by the `infra-atlas` INPUT
    # of the flake (locked in flake.lock), not by a builtins.getFlake:
    # the getFlake made tower's evaluation impure. Bump of the atlas project
    # = `nix flake update infra-atlas`.
    # Catch-up of critical units not started after a boot: systemd never
    # restarts a unit whose dependency failed (see the header of the
    # module, measurement of 2026-11-17: 5 h of matrix outage after a postgres
    # recovery postgres).
    ../../services/boot-recovery
    # Typing practice (typer.marcpartensky.com): static front-end and
    # race rooms /ws served by the same socket. The module and the package
    # come from the typer flake (input above, its own repo): Rust binaries
    # typer-server + terminal client typer-race, the Python of services/typer is
    # no longer deployed (kept under legacy/ in the typer repo).
    inputs.typer.nixosModules.default
    inputs.infra-atlas.nixosModules.default
    # mnemo.marcpartensky.com: retention engine (conversation scoring,
    # explanation sheets, podcast and typing sources). Standalone flake in its
    # own repo (/home/marc/git/mnemo); k3s pod + dedicated database come from
    # the module.
    inputs.mnemo.nixosModules.default
    # Capi (capi.marcpartensky.com): the shell, launcher of the web apps.
    # Own repo /home/marc/git/capi, imported by the `capi` input of
    # the flake. It is the single login door (Pangolin SSO on the shell), so
    # the sub-app frames never show a login form of their own.
    inputs.capi.nixosModules.default
    # Kube (kube.marcpartensky.com): the k3s deployment panel, the app that used
    # to be capi's native K3s panel. Own repo /home/marc/git/kube, imported by
    # the `kube` input of the flake; systemd unit on tower, loopback 9153.
    inputs.kube.nixosModules.default
    inputs.mcpdoc.nixosModules.default
    # Arr (arr.marcpartensky.com): the phone front for Radarr and Sonarr.
    # Own repo /home/marc/git/arr, imported by the `arr` input of the flake;
    # systemd unit on tower, loopback 9163.
    inputs.arr.nixosModules.default
    # Vault Share (vault-share.marcpartensky.com): the Vaultwarden sharing page
    # for the Hermes account. Own repo /home/marc/git/vault-share, imported by
    # the `vault-share` input of the flake; systemd unit on tower, loopback 9162.
    inputs.vault-share.nixosModules.default
    # Boomers (boomers.marcpartensky.com): the wealth pivot age dashboard.
    # Own repo /home/marc/git/boomers, imported by the `boomers` input of the
    # flake; systemd unit on tower, loopback 9172, no SSO (public data).
    inputs.boomers.nixosModules.default
  ];

  # Fake Bluetooth headset identity (HFP, 20/12/2026): `bt-sink on`
  # presents tower as "JBL Tune Buds 3" (Harman public address from
  # secrets/bose-btsh.yml, headset CoD below, A2DP sink + HFP duplex
  # relay to marc's PipeWire session, Just-Works pairing agent).
  # Replaces the removed btsh-bose-hub GATT service.
  services.btSink = {
    enable = true;
    alias = "JBL Tune Buds 3";
    class = "0x240404";
    # Relay playback goes to the TV over HDMI (card 0 device 3,
    # "Beyond TV"), not the analog Line Out (hw:1,0).
    hardwarePlaybackDevice = "hw:0,3";
    # Off since 24/12/2026: btsh.hfpip_server left ~/git/btsh/client with the
    # Rust rewrite, so the unit crashed every 3 s.
    hfpModem.enable = false;
    # Persistent presentation: `bt-sink autostart on` marks the state
    # dir; the bt-sink units then come up at boot (see default.nix).
    autostart = true;
  };
  # Without the modem, bt-sink autostarts the call relay (local mic to the
  # phone, call recording): keep it for an explicit `bt-sink on`.
  systemd.services.bt-sink-hfp-relay.wantedBy = lib.mkForce [];
  # Earbuds-shaped PipeWire Bluetooth surface on every user session:
  # A2DP sink only with an SBC/AAC/aptX codec set (no LDAC, no A2DP
  # source), HFP AG for the btsh modem. Without this a stray session
  # (e.g. hermes) re-registers the full car-kit endpoint set.
  environment.etc."wireplumber/wireplumber.conf.d/51-btsink.conf".text = ''
    monitor.bluez.properties = {
      "bluez5.roles" = "[\"a2dp_sink\", \"hfp_ag\"]"
      "bluez5.headset-roles" = "[\"hfp_ag\"]"
      "bluez5.codecs" = "[\"sbc\",\"aac\",\"aptx\",\"aptx_hd\"]"
    }
    wireplumber.settings = {
      "device.restore-routes" = false
      "device.routes.mute-on-alsa-playback-removed" = false
      "device.routes.mute-on-bluetooth-playback-removed" = false
      "device.routes.default-sink-volume" = 0.4
      "device.routes.default-source-volume" = 0.4
    }
    # The analog card is played by the bt-sink relay over direct ALSA;
    # keep WirePlumber/ACP away from it (route apply kept muting it).
    monitor.alsa.rules = [
      {
        matches = [ { device.name = "alsa_card.pci-0000_04_00.6" } ]
        actions = { update-props = { "device.disabled" = true } }
      }
    ]
  '';
  # WirePlumber must run the systemwide profile on tower: the default
  # "main" profile gates monitor.bluez on monitor.bluez.seat-monitoring,
  # which requires an active logind seat. marc's session here has no seat
  # (headless server), so the Bluetooth monitor never started and no
  # A2DP/HFP endpoints were ever registered with bluetoothd — silently
  # (proven live 2026-12-20: `-p main-systemwide` registers the endpoints
  # within a second, the default profile never does).
  systemd.user.services.wireplumber.serviceConfig.ExecStart =
    lib.mkForce [ "" "${config.services.pipewire.wireplumber.package}/bin/wireplumber -p main-systemwide" ];
  sops.secrets.bose_btsh_mac = {
    sopsFile = ../../secrets/bose-btsh.yml;
  };
  sops.secrets.tower_bt_addr = {
    sopsFile = ../../secrets/bose-btsh.yml;
  };
  # bluetoothd reverts external CoD changes to its configured class:
  # align main.conf on the headset class so hciconfig (bt-sink on) and
  # bluetoothd agree. Overrides the shared module's 0x000540.
  hardware.bluetooth.settings.General.Class = lib.mkForce "0x240404";

  # hermes drives marc's desktop through niri
  # (`NIRI_SOCKET=/run/hermes-niri/niri.sock niri msg ...`): socket-activated
  # proxy, the outbound side stays marc because niri only answers its own uid.
  my.niriIpcBridge.enable = true;

  # Purge of Alexandre's guest agent, removed from the flake on 2026-11-24 (own OS
  # user, own HERMES_HOME, Pangolin domain, Zitadel project). This one-shot
  # deletes the old home, which contains its state.db (conversations, memory,
  # sessions): without it the folder survives the user deletion.
  # ConditionPathExists makes it inert once the folder is erased, so it
  # costs nothing afterwards (and it can be removed from the flake next time).
  systemd.services."alexandre-home-purge" = {
    description = "Purge /var/lib/alexandre (guest agent Hermes retire)";
    wantedBy = [ "multi-user.target" ];
    unitConfig.ConditionPathExists = "/var/lib/alexandre";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.coreutils}/bin/rm -rf /var/lib/alexandre";
    };
  };

  # Boot safety net: restarts matrix / immich / attic if they are
  # not active within 2 h after boot, 6 attempts max per unit.
  services.bootRecovery.enable = true;

  # Watchdog against slow crash loops (see services/system-health-guard).
  # Stops a looping unit, reports failed and CPU-hot units in Matrix.
  services.system-health-guard.enable = true;

  # pqbox encrypted backups in three tiers (daily core, weekly
  # volume, manually pruned). Public key in services/backup-pqbox,
  # private key sealed at marc's only. Cf. the module for details.
  # Since 2026-11-14 the PRODUCER is the laptop (03:10): here we are
  # only the safety net, we run at 05:00 and do nothing if an archive
  # less than 4 h old already exists (laptop on at night, or not).
  services.backup-pqbox = {
    enable = true;
    coeurAt = "*-*-* 05:00:00";
    skipIfFresh = 4;
  };

  # Kube (kube.marcpartensky.com): the cluster panel (Deployments, start / stop
  # / restart a row, node pool). Extracted from capi, which no longer carries
  # kubectl. Public door behind the Pangolin SSO; the tailnet twin is what the
  # capi tile frames.
  services.kube.enable = true;

  # Boomers (boomers.marcpartensky.com): the wealth pivot age dashboard
  # (own repo /home/marc/git/boomers). Static page over public Fed/Census/CDC
  # data, loopback 9172, Pangolin resource without SSO (shareable by link).
  services.boomers.enable = true;

  # mcpdoc: the MCP servers of tower, documented (own repo /home/marc/git/mcpdoc).
  # hermes.enable: a second instance on 9155 serves the Hermes view (memory,
  # skills, cron, profiles) and the public door targets it, so the personal
  # data stays behind the SSO gate; the tailnet twin (9154) documents MCP only.
  services.mcpdoc.enable = true;
  services.mcpdoc.hermes.enable = true;

  # Arr (arr.marcpartensky.com): the phone front for Radarr (:8086) and
  # Sonarr (:8006): library, catalogue add, missing search, download queue
  # over their v3 APIs. Public door behind the Pangolin SSO; the tailnet
  # twin is what the capi radarr/sonarr tiles frame.
  services.arr.enable = true;

  # Vault Share (vault-share.marcpartensky.com): every item of the Vaultwarden
  # vault on one page, with one tap to move the selected cipher into an
  # organization collection the Hermes account can read (no duplicate secret,
  # revocable from the same page). Own repo /home/marc/git/vault-share.
  # Unlocked with the vault master password: that password never leaves the
  # process memory, never touches the disk, and Vaultwarden stays host-only.
  services.vault-share = {
    enable = true;
    # Compiled from source again: the laptop's store has room since it was
    # garbage-collected (129 GiB free on 11/12/2026) and it is the configured
    # remote builder, so `just nixos` builds the crate there and copies it back.
    # `prebuilt = true` stays in the module for the days no builder answers.
  };

  # Interactive 3D atlas of the infra (cluster, network, agent, MCP, tasks, auth,
  # backups): atlas.marcpartensky.com behind the Pangolin SSO, loopback port.
  services.infraAtlas.enable = true;

  # Spending tracking page (finance.marcpartensky.com).
  services.financeDashboard.enable = true;

  # Typing practice (typer.marcpartensky.com): Rust server typer-server
  # (static + rooms /ws), terminal client typer-race. The solo
  # terminal version stays ttyper (users/marc/packages.nix).
  services.typer.enable = true;

  # mnemo (mnemo.marcpartensky.com): retention engine. Runs as a k3s POD
  # (hostNetwork, 127.0.0.1:9152) to stay reachable by Pangolin like the
  # other host services, with its own Postgres database. The OCI image is
  # built on the laptop (`nix build .#image`) and dropped into
  # /var/lib/hermes/mnemo/mnemo-oci.tar; the module imports it into containerd.
  # Nothing compiles Rust on tower.
  services.mnemo.enable = true;

  # LLM usage dashboard (usage.marcpartensky.com): own repo, the module comes
  # from the usage flake. The secrets stay here, in the encrypted files that
  # already hold them: the module only declares which value each unit reads.
  services.usageDashboard = {
    enable = true;
    sopsFile = ../../secrets/usage-dashboard.yml;
    deepseekSopsFile = ../../secrets/deepseek.yml;
    geminiSopsFile = ../../secrets/hermes-gemini.yml;
    # Alertes Claude (Gotify, donc aussi la salle Matrix via le pont) : le role
    # claude-plan sonde les quotas toutes les 60 s et ne notifie que sur
    # transition (fenetre epuisee / fenetre de retour). Le jeton est celui
    # provisionne par gotify-pont-provision ci-dessus, pas un secret sops.
    gotifyUrl = "https://gotify.marcpartensky.com";
    gotifyTokenFile = "/var/lib/gotify-pont/usage_token";
  };

  # Capi (capi.marcpartensky.com): the shell, launcher of the web apps and of
  # the Android app (application id com.marcpartensky.capi). Own repo
  # /home/marc/git/capi; the module ships the unit and the Pangolin
  # resource. SSO on the shell: one login for the whole superapp, the sub-app
  # frames mint their own resource session silently behind it.
  services.capi.enable = true;

  # Dev on prod, the way marc works: capi.marcpartensky.com serves the working
  # tree itself. A systemd unit (as marc) runs vite with HMR plus cargo watch on
  # the shell, so a saved file is live in about a second, back and front, with
  # no nix build, no image, no commit and no rollout. The tailnet name
  # (`https://capi`) points at the same vite port through modules/intra-hosts.nix.
  services.capi.dev.enable = true;

  # The offline screen follows the runner by itself: every ten minutes the
  # keeper asks the capybara pod (loopback 8917) whether its assets moved and,
  # when they did, rebuilds and reinstalls `/maintenance.html` -- the copy the
  # phone downloads while it can, and plays when it cannot. So a runner deployed
  # between two APK builds still reaches the outage screen: no APK rebuild, no
  # `just maintenance-assets` by hand.
  services.capi.screenkeeper.enable = true;

  # Benchmark sub-app on its own public domain, without SSO
  # (benchmark.marcpartensky.com -> 127.0.0.1:9184, services/capi-benchmark).
  # The Capi tile keeps its own entry; this only adds the public door.
  services.capi-benchmark.enable = true;


  # marc's presence (Rust): devices, location, forecast, CPU reservation.
  services.presence.enable = true;
  # Office networks (245 Park Ave). A MAC per access point: the one below was
  # observed on the office wifi on 24/11 (323 min of office hours, not the home
  # gateway) and is kept as the first declaration. The Mac's gateway MAC is
  # enough to say "at work" from the first tick.
  services.presence.officeGatewayMac = ["24:2d:6c:df:87:92"];
  # Public egress address of the office network, filled in when known (the
  # Mac on an office gateway teaches it automatically to office_ips.json):
  # it is what lets the phone ALONE say "at work" while the Mac stays home.
  services.presence.officeEgressIp = [];

  # Hard limits: outside these hours no Hermes automation may run.
  # Hours are LOCAL time on tower = America/New_York (NYC), never UTC.
  #   weekday (Mon-Fri): 02:00-08:00, 10:00-12:00, 14:00-17:00
  #   weekend (Sat-Sun): 03:30-08:00 only — nothing runs in the NYC daytime.
  # Written to /var/lib/hermes/presence-dashboard/presence.json, read by the
  # presence service (verdict of automatic runs) and by the `within-window`
  # gate that opens every frequent cron script.
  services.presence.automationWindows = [
    {
      days = "1-5";
      start = "02:00";
      end = "08:00";
    }
    {
      days = "1-5";
      start = "10:00";
      end = "12:00";
    }
    {
      days = "1-5";
      start = "14:00";
      end = "17:00";
    }
    {
      days = "0,6";
      start = "03:30";
      end = "08:00";
    }
  ];

  # UCPA stays finder (ucpa.marcpartensky.com): dated sessions,
  # price and spots, package/age/duration/price filters on the browser side.
  services.ucpaApp.enable = true;

  # NYC events aggregator (event.marcpartensky.com): Meetup + Luma in one list,
  # filters for date window, time of day, radius around home/office, source,
  # price, headcount, theme and city, all applied on the browser side.
  services.cityEvents.enable = true;
  # Deck <-> kanban bridge: route to the pod on 127.0.0.1:9156, plus its
  # Postgres role and database (services/deckbridge -> repo /home/marc/git/deckbridge).
  services.deckbridge.enable = true;
  # Capybara Runner: route + Postgres role for the k3s pod (services/capybara).
  services.capybara.enable = true;
  # Personal Vault (aivault.marcpartensky.com): zero-knowledge context store for
  # the agents. Pod on loopback 9165, Postgres role/db ensured by the module,
  # OIDC client "aivault" of the Zitadel project "AI Vault" (403178248449556780).
  # The env file holds the session secret, the OIDC client secret and the
  # bootstrap token; it is the only secret this service needs.
  services.personal-vault = {
    enable = true;
    secret.envFile = config.sops.secrets."personal-vault/env".path;
  };
  sops.secrets."personal-vault/env" = {
    sopsFile = ../../secrets/personal-vault.yml;
    key = "env";
  };
  services.pangolinAccess.enable = true;
  # Matrix client (chat.marcpartensky.com): Cinny pointed at the local Synapse,
  # the tile of the superapp. Static bundle from the upstream release, no build.
  services.cinny.enable = true;
  services.trynix.enable = true;
  # Login UI of ZITADEL: enabled last so the Pangolin resource (newt
  # blueprint) and the token-file path are in place at the same activation.
  services.zitadelAccountUi.enable = true;
  services.basicProfile.enable = true;

  # Paperclip (paperclip.marcpartensky.com): self-hosted orchestration of AI
  # agents, the app from NetworkChuck's video. Official ghcr image pulled by
  # podman, external Postgres, Sablier door in front, SSO Zitadel via Pangolin.
  services.paperclip.enable = true;

  services.windmillFleet = {
    enable = true;
    role = "server";
    expose = true;
    # No Windmill login: the application OIDC is an Enterprise feature in
    # CE (stubs), and Pangolin already authenticates via Zitadel upstream.
    noAuth = true;
    baseUrl = "https://windmill.marcpartensky.com";
  };

  # Hermes sessions launched by marc (herdr panes, shared HERMES_HOME, cf
  # users/marc/home.nix) write into /var/lib/hermes/.hermes. The hermes group
  # (users.nix) plus the g+rw chmods of the hermes module cover the existing
  # setup; these ACLs guarantee traversal of /var/lib/hermes (2770) and that
  # files created by marc stay readable by the service. Pattern taken from
  # services/amazon-mcp.
  #
  # 2026-11-25: group WRITE on the .hermes directory itself must stay disabled.
  # hermes-agent 514e2cbd refuses a group-writable home for its control socket
  # (home_mode_unsafe, hermes_cli/gateway_runtime_discovery.py): with the mask
  # at rwx, EVERY agent-mode cron run failed with GatewayUnavailableError
  # (unsafe_control_permissions) - 55 failures on 24/11, all the watches
  # (tunnel, inbox, cpu) were dead. The home mask is therefore r-x (mode 0750):
  # marc keeps read + traversal, and the default entries (d:u:marc:rwx) still
  # give rwx on files created afterwards (plugins/, sessions/...). Verified on
  # 25/11: marc writes nothing at the first level of .hermes (only
  # plugins/herdr-agent-state belongs to him).
  #
  # The mode needs three layers because two other actors keep rewriting it:
  #   - the hermes-agent-setup activation snippet chmods 2770 on the home at
  #     every activation, and a chmod on an ACL-carrying directory resets the
  #     mask to rwx: covered by the activationScripts step below, ordered
  #     after that snippet;
  #   - every credential save re-chmods the home to 0700 at RUNTIME:
  #     secure_parent_dir() in hermes_constants.py (auth.py _save_private_json
  #     -> auth.json, which lives at the home root) has no managed-install
  #     carve-out, unlike apply_secure_dir_policy(). Observed 2026-11-25
  #     02:06:59: auth save, mode 750 -> 700, marc locked out while the gateway
  #     kept running. Root fix: the hermes-agent package patch declared in
  #     services/hermes (hermes-agent-managed-home.py). Until that package is
  #     deployed, the hermes cron job `home-mode-guard` re-applies the mode
  #     within two minutes.
  #
  # Do NOT go back to a `Match User hermes` + `StrictModes no` block to
  # bypass StrictModes (that was the state of 2026-11-14): StrictModes is not
  # an allowed directive in a Match block, sshd then rejects ALL its
  # configuration and the system build fails, not just the access.
  # There is nothing to bypass anyway: the authorized keys are
  # declarative, sshd reads them in /etc/ssh/authorized_keys.d/hermes and does
  # not look at the home. Verification done: `ssh hermes@127.0.0.1` with
  # a public key answers with the home in 2770.
  systemd.tmpfiles.rules = [
    "d /var/lib/hermes/.hermes 0750 hermes hermes -"
    "a /var/lib/hermes - - - - u:marc:--x,m::rwx"
    "a /var/lib/hermes/.hermes - - - - u:marc:r-x,d:u:marc:rwx,m::r-x,d:m::rwx"
    "a /var/lib/hermes/.hermes/plugins - - - - u:marc:rwx,d:u:marc:rwx,m::rwx,d:m::rwx"
  ];

  # Do not trust the tmpfiles order alone: the activation snippet
  # hermes-agent-setup (hermes-agent module) redoes a `chmod 2770` on the home
  # on EVERY activation, and on a folder carrying an ACL a chmod resets the
  # mask to rwx - home_mode_unsafe falls back into the trap even when the rule
  # `a` above is correct (observed on 2026-11-25: mode back to 2770
  # after switch, all the agent cron jobs in GatewayUnavailableError). We
  # therefore reapply mode + r-x mask AFTER this snippet. The same pair is what
  # the cron job `home-mode-guard` replays at runtime, because every credential
  # save re-chmods the home to 0700 (secure_parent_dir, no managed carve-out)
  # until the patched hermes-agent package of services/hermes is deployed.
  # Simulation verified on 25/11: chmod 2770 -> discover inaccessible ;
  # setfacl -m m::r-x -> discover ready.
  system.activationScripts."hermes-home-acl-mask" =
    lib.stringAfter [ "hermes-agent-setup" ] ''
      chmod 0750 /var/lib/hermes/.hermes
      ${pkgs.acl}/bin/setfacl -m u:marc:r-x,d:u:marc:rwx,m::r-x,d:m::rwx /var/lib/hermes/.hermes
    '';

  # systemd journal: without a cap, journald climbs to 10 % of the filesystem,
  # i.e. ~18 GB on the root dataset (186 GB). Same fix as
  # profiles/anywhere (500M): we keep enough to diagnose a week, not
  # enough to fill a pool already at 96 %. The rest of /var/log (atop, 3 days
  # wanted) is not concerned. 1G held a full week with room to spare; 500M
  # keeps ~4 days, and every MB here is page cache charged to the "used" line.
  services.journald.extraConfig = "SystemMaxUse=500M";

  # Cap on the ZFS ARC cache. Without it, zfs_arc_max is 0 (default) and the
  # cache climbs to ~61 GB out of 62, which pushes the services and builds
  # into swap: eval measurement 236 s under pressure versus 90 s at rest.
  # This parameter applies at module load, so at boot.
  # 8 GiB since 05/12/2026 (was 16): measured after eviction settled, 60 s windows
  # 16 GiB -> 464 misses/min, 12 GiB -> 230, 8 GiB -> 605 (10 reads/s), hit ratio
  # 99.98-99.99 % in all three cases and IO pressure back to 0.00. The upper half
  # of the cache was dead weight: 8 GiB holds the hot Nix/store working set.
  boot.kernelParams = ["panic=10" "zfs.zfs_arc_max=8589934592"];

  # Hot application, without reboot: a no-op at boot (the value is already
  # set by the kernel parameter) and immediate effect at the first switch.
  systemd.services.zfs-arc-cap = {
    description = "Caps the ZFS ARC cache at 8 GB";
    wantedBy = ["multi-user.target"];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.writeShellScript "zfs-arc-cap" ''
        want=8589934592
        cur=$(cat /sys/module/zfs/parameters/zfs_arc_max)
        if [ "$cur" != "$want" ]; then
          echo "$want" > /sys/module/zfs/parameters/zfs_arc_max || true
        fi
        echo "zfs_arc_max=$(cat /sys/module/zfs/parameters/zfs_arc_max)"
      ''}";
    };
  };

  # Compressed swap in RAM: 25% of memory, i.e. ~15 GB, to prevent the
  # slightest pressure from going to the NVMe. Replaces the disk as the first
  # swap level.
  zramSwap = {
    enable = true;
    memoryPercent = 25;
    algorithm = "zstd";
    # Priority of the compressed swap, not just its activation. nixpkgs default
    # = 5, versus disk swap at 100: the kernel ALWAYS takes the highest,
    # so the NVMe was consumed first and zram was never used
    # (measurement 2026-11-14: 13.5 GB out of 16 GB of disk swap used, 120 KB out of
    # 15.6 GB of zram). Anonymous pages now compress in RAM
    # before touching the disk, which removes the freezes of several
    # tens of seconds of the desktop backend and sshd.
    priority = 110;
  };

  # With a capped cache and zram, no point in pushing anonymous pages
  # out at 60%: we keep them in RAM.
  boot.kernel.sysctl."vm.swappiness" = 10;

  # Hardware watchdog. 30 s was short enough for a legitimate long stall (ZFS
  # scrub, a big swap-in, a journal flush) to look like a hang and become a
  # hard reset: 15 boots between 2026-11-10 and 2026-11-24, most of them
  # unclean, each one cutting the newt tunnel and putting every domain in
  # 502/503/504 for a few minutes, tower itself unreachable. 2 min keeps the
  # safety net without the false positives. `panic=10` above stays: a real
  # panic must not leave a headless host hung.
  systemd.settings.Manager.RuntimeWatchdogSec = "2min";

  # Slow crash loops: NOT handled here on purpose.
  # A manager-wide DefaultStartLimitIntervalSec=15min looked like the obvious
  # one-line fix to "5 starts per 10 s never fills when each attempt lives 20 s",
  # but systemd counts TIMER activations as starts: the guard below runs every
  # 60 s, beef-tunnel-sync and tunnel-health-probe every minute too, so they all
  # reached 5 starts in the window and ended in start-limit-hit — the watchdog
  # killed itself and every timer-driven oneshot went dead (measured
  # 05/12/2026, system-health-guard.service: Result=start-limit-hit).
  # The loop is handled where it can be expressed precisely instead:
  #   - containers: StartLimitIntervalSec=900 + RestartSec=10 in
  #     services/quadlets/render.sh (and per-service `podman create` units);
  #   - systemd units: services/system-health-guard stops what actually burns
  #     CPU and reports it in Matrix;
  #   - units that must retry forever set startLimitIntervalSec = 0 themselves
  #     (the SSH tunnels to the sleeping Mac/phone, autossh-rack-tunnel).

  boot.kernelModules = ["vkms"];
  boot.initrd.secrets."/etc/secrets/zfs-root.key" = "/etc/secrets/zfs-root.key";

  networking.firewall = {
    enable = true;
    allowedTCPPorts = [
      2022
      8083 # Pangolin / Apps
      8050
      # 5432 is NOT here: postgres still listens on `*` (windmill sets it),
      # but only services/windmill opens 5432, and on tailscale0 alone. It was
      # open on the LAN until 06/12/2026 for nothing: no pg_hba line accepts
      # 192.168.1.0/24, so the only answer was "no pg_hba.conf entry".
      6080 # noVNC (client VNC web de la session niri)
      8089 # rustguac
      8443 # KasmVNC
      8200 # Vault
      21115 21116 21118 # RustDesk
      8080 # Dioxus dev (winnie UI)
      22000 # Syncthing (transport TCP direct, cf. services/syncthing)
    ];
    # Syncthing : QUIC (22000/udp) et la decouverte locale (21027/udp).
    # L'option openDefaultPorts ne s'applique pas (service home-manager de marc,
    # pas services.syncthing), donc les ports doivent etre declares ici. Sans
    # eux, tower ne recoit aucune connexion entrante : le tel doit passer par
    # une adresse que tower initie lui-meme.
    allowedUDPPorts = [ 22000 21027 ];
  };

  # Server keepalive. Without it, a client that disappears (closed laptop, killed
  # Desktop window, tunnel dropped) leaves a half-open session on tower forever:
  # sshd default ClientAliveInterval is 0, i.e. it never probes. Measured
  # 07/12/2026: an abandoned `hermes serve` (430 MB) was still attached to a
  # session whose peer had been gone for 3 h, because logind kept the session
  # `active` and the backend dies only with its session. 30 s x 3 makes sshd drop
  # a dead peer in <= 90 s, which closes the session and the backend with it; it
  # also keeps NAT/tunnel state alive on idle links.
  services.openssh.settings = {
    ClientAliveInterval = 30;
    ClientAliveCountMax = 3;
    TCPKeepAlive = true;
  };

  users.users.hermes.openssh.authorizedKeys.keys = lib.mkAfter [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMdX5m7b8xWL/9ZUeFRxahB4YY0v2rAV5CCFv8xTOlUh marc@Air-de-Marc"
    # marc@tower: the LOCAL key of marc's tower session, i.e. the one the
    # Desktop window uses (gateway-connections.json declares an ssh connection to
    # hermes@127.0.0.1). Without it the window boots "Permission denied
    # (publickey)" and the app stays empty. /var/lib/hermes must stay 2750 for
    # sshd StrictModes, otherwise every key is refused with "bad ownership or
    # modes for directory /var/lib/hermes".
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAkrh5qlOm1ywCaAHzZujK9G4S5ivoUt0lmqU1j+ktUb marc@tower"
    # Laptop (hermes@nixos), added on 2026-11-14: it is the one that pulls the
    # pqbox backups over SSH (pg_dump + tar of the Hermes state in streaming).
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMTNk2eJYoD87QP/Ajg6iCX/EwYCjVVvoTfTAFqh2qnW hermes@laptop"
  ];

  # Mode and ACL of /var/lib/hermes (sshd StrictModes requirement): see the
  # tmpfiles rules higher up in this file.


  # Authorized keys for marc, in addition to the RSA key of users.nix:
  #   - root@anywhere: SSH access from the VPS via wg1 (10.100.0.3), without depending
  #     on the box's public IP or a forward.
  #   - marc@Air-de-Marc: the Mac, for `ssh tower` which goes through rack
  #     (ProxyJump), wherever it is.
  users.users.marc.openssh.authorizedKeys.keys = lib.mkAfter [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAc2f6U09CWD2yQNcyGz6Pz9EN3aJzvdCvr7FrSSgpwx root@anywhere"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMdX5m7b8xWL/9ZUeFRxahB4YY0v2rAV5CCFv8xTOlUh marc@Air-de-Marc"
  ];

  networking.hostName = "tower";

  # IPv6 to GitHub's container CDN resets every multi-MB transfer from this host
  # (measured 09/12/2026: 20 MB from github.com over IPv4 in 2 s, the same blob
  # over IPv6 dies with "read: connection reset by peer" while small requests
  # pass, and the MTU probe is clean up to 1450). That left the octo image
  # un-pullable by both kubelet and podman. Pinning the CDN's A record sends
  # :443 over IPv4. DROP THIS BLOCK once IPv6 reaches that CDN cleanly again.
  networking.hosts."185.199.110.154" = [ "pkg-containers.githubusercontent.com" ];
  sops.defaultSopsFile = lib.mkForce ../../secrets/tower.yml;

  # Gotify moved to anywhere (2026-11-20): all of tower's consumers
  # go through the public URL (Pangolin -> site `rack`) with their
  # application tokens already in place. Without this line the
  # gotify-matrix bridge, mesh-dashboard and the gateway hook would target
  # 127.0.0.1:8070, where nothing listens anymore.
  services.gotifyMatrix.gotifyUrl = "https://gotify.marcpartensky.com";
  # No more Gotify postgres cluster here: the bcrypt alignment of the admin
  # account is done on the VPS, not from tower (which only has an application token).
  services.gotifyMatrix.localDatabase = false;
  # Application token of the "mesh-dashboard" Gotify application, provisioned by
  # gotify-pont-provision and handed to the dashboard's system user: the tailnet
  # transitions (node joining, offline, back, leaving) are pushed into Gotify,
  # hence copied into the Matrix room by the relay.
  services.gotifyMatrix.meshTokenOwner = "mesh-dash";
  # Jeton de l'application "usage-dashboard" : le role claude-plan du dashboard
  # le poste quand une fenetre Claude (session 5 h, semaine) est epuisee, et une
  # seconde fois quand elle revient. Le fichier fait foi, il est reutilise tel
  # quel a chaque activation.
  services.gotifyMatrix.extraApplicationTokens = [
    {
      name = "usage-dashboard";
      file = "usage_token";
      owner = "hermes";
    }
    # The datap server (user service of marc) announces which client connects and
    # which one leaves: gotify.token_file in ~/.config/datap/config.yml.
    {
      name = "datap";
      file = "datap_token";
      owner = "marc";
    }
  ];

  # Zitadel admin PAT (encrypted in secrets/zitadel.yml, tower recipient)
  # materialized readable by hermes: used for occasional admin operations
  # via the REST API (OIDC app creation, inspection) as long as the upstream
  # zitadel-mcp is not provisioned (missing zitadel_mcp_env secret).
  sops.secrets."zitadel_mcp_pat" = {
    sopsFile = ../../secrets/zitadel.yml;
    owner = "hermes";
    group = "hermes";
    mode = "0400";
  };

  nixpkgs.overlays = [ inputs.ankimcp.overlays.default ];

  # ACME/Let's Encrypt: NO LONGER USED on tower. The public DNS
  # (*.marcpartensky.com) is a wildcard to the VPS 104.129.12.158 (Pangolin),
  # so an http-01 challenge can never reach tower (behind NAT):
  # each ACME vhost ended in "order-renew ... failed", and a contact
  # admin@example.com is refused anyway by Let's Encrypt
  # ("contact email has forbidden domain example.com").
  # The local nginx vhosts below are therefore HTTP loopback, intended to be
  # exposed by a Pangolin/newt resource which carries the TLS itself.
  # If ACME ever comes back here: security.acme.defaults.email = "<real email>";
  # (the old security.acme.email option is deprecated) + acceptTerms = true.

  services.hermes.enableMatrixToken = true;

  # NanoGPT gateway (secrets/hermes-nanogpt.yml, tower's age key is the only
  # recipient). Declares the `nanogpt` provider and its three models so both
  # desktop clients connected to this backend (tower and the macOS app) list
  # them in the picker. The key is still the placeholder: requests answer 401
  # until marc tops the account up and the real NANOGPT_API_KEY is encrypted
  # into secrets/hermes-nanogpt.yml.
  services.hermes.enableNanogptToken = true;

  # Hardware reservation of the 2 physical cores 6 and 7 (cpu12 to cpu15) to
  # hermes.slice: tower is the only host where the gateway runs permanently,
  # and the isolation only holds on this hardware (16 threads). The other hosts
  # leave the value at null: their CPUs do not exist and an invalid AllowedCPUs
  # would prevent hermes-agent from starting.
  services.hermes.cpuIsolation = "12-15";
  # False from the start: the value of secrets/hermes-discord.yml is a
  # PLACEHOLDER (not a Discord token), and discord.py is not in the sealed
  # venv. With this flag at true, the gateway still enabled the platform
  # (auto-enable as soon as a token exists in .env) then failed with
  # "No adapter available for discord": hence the Discord backend "down" shown
  # permanently in the dashboard. Discord goes through services/discord-bot
  # (marc's bot) -> Hermes API server -> discord-bridge profile: it is THIS
  # path that serves Discord, and it requires no token on the Hermes side.
  # To enable it natively one day (Discord voice): create a SECOND
  # Discord application (a token is not shared between two processes),
  # replace the placeholder in secrets/hermes-discord.yml, set this flag
  # to true and add "discord" to extraDependencyGroups (services/hermes).
  services.hermes.enableDiscordToken = false;

  # ========================================================================
  # RUSTGUAC - Rust Gateway (replaces Guacamole Java)
  # ========================================================================
  services.rustguac = {
    enable = true;
    host = "127.0.0.1";
    port = 8089;
    # guacd has no TLS here: it listens on loopback, and rustguac must speak
    # the same protocol as it (tls = true on both sides, or false on both
    # sides, otherwise the guacamole connection is not established).
    guacd = { host = "127.0.0.1"; port = 4822; tls = false; };
    vault = {
      address = "http://127.0.0.1:8200";
      rootTokenFile = "/run/secrets/vault-rustguac-root-token";
      mountPath = "secret";
      basePath = "rustguac";
    };
    # OIDC DISABLED (2026-09-29): rustguac 1.10.0 expects redirect_uri (not
    # redirect_url), default_role, extra_scopes, and a LITERAL client_secret or
    # the OIDC_CLIENT_SECRET variable (not a file path). Above all, one must
    # first create the OIDC app in Zitadel: client "rustguac", redirect
    # https://guac.marcpartensky.com/auth/callback, then expose the vhost via a
    # Pangolin resource. To enable it:
    #   oidc = { issuerUrl = "https://auth.marcpartensky.com"; clientId = "rustguac";
    #            clientSecretFile = "/run/secrets/rustguac-oidc-client-secret";
    #            redirectUri = "https://guac.marcpartensky.com/auth/callback";
    #            defaultRole = "operator"; extraScopes = [ "groups" ]; };
    # In the meantime, auth is by API key (`rustguac add-admin`).
    oidc = null;
    recording = {
      enable = true;
      path = "/var/lib/rustguac/recordings";
      maxDiskPercent = 80;
    };
    # No rate limiting here: nginx is in front, and rustguac recommends
    # it disabled behind a reverse proxy.
    rateLimit = false;
    trustedProxies = [ "127.0.0.1/32" ];
  };

  # ========================================================================
  # KASMVNC - Remote Plasma 6 desktop (X11)
  # ========================================================================
  services.kasmvnc = {
    enable = true;
    user = "marc";
    # :1 is ALREADY taken by marc's graphical session (Xwayland :1):
    # kasmvncserver then refuses to start ("tower:1 is taken because of
    # /tmp/.X1-lock") and the unit loops until start-limit-hit.
    display = ":20";
    geometry = "1920x1080";
    port = 8443;
    tls = {
      certFile = "/run/secrets/kasmvnc-cert-pem";
      keyFile = "/run/secrets/kasmvnc-key-pem";
    };
    passwordFile = "/home/marc/.kasmpasswd";
    # Plasma 6, NOT in Wayland: KasmVNC is an X server (Xkasmvnc) and cannot
    # host any Wayland DE (kasmtech/KasmVNC#193 - KWin would need patching).
    # startplasma-x11 provides the complete X11 session: taskbar at the bottom
    # (look-and-feel org.hermes.kasm.desktop, konsole + LibreWolf pinned),
    # KRunner, Dolphin, System Settings.
    desktop = "plasma";
    # Pangolin (auth.sso-enabled = true on the kasm resource below) already gates
    # kasm.marcpartensky.com: without this, after the Pangolin SSO, KasmVNC asked again
    # for ITS OWN Basic Auth (password generated by kasmvncpasswd), a double
    # login that even vnc.marcpartensky.com (noVNC) does not impose.
    disableBasicAuth = true;
    # On-demand desktop: nothing starts it at boot (neither default.target nor
    # kasmvnc-kick). The Sablier door below is the only entry point.
    startAtBoot = false;
    # The viewer of Hugues's PC screen (see huguesViewerPrelude above): tigervnc
    # for the client, the prelude for the launch itself.
    extraPackages = [ pkgs.tigervnc ];
    sessionPrelude = [ huguesViewerPrelude ];
  };

  # ========================================================================
  # KASMVNC ON-DEMAND - Sablier door
  # ========================================================================
  # The desktop costs ~1 GB of RSS (Plasma 352 Mo, kwin 108, Xvnc 126,
  # kasmvncserver 30x2, ksmserver 95, kaccess 94, startplasma 34 - measured
  # 05/12/2026) for a few minutes of use per week, so it is stopped when idle
  # and started by the first request.
  #
  # Sablier runs ONE provider per process and the podman instance cannot touch
  # a systemd unit, so this door is carried by the second daemon,
  # `sablier-systemd` (services/sablier, provider systemd, port 10001).
  #
  # The door is a SYSTEM unit: starting marc's USER unit needs the system bus
  # (`systemctl --user -M marc@.host`, the same call kasmvnc-kick and the
  # activation script already make). It declares itself to Sablier with a
  # section in its own file:
  #
  #   [X-Sablier]
  #   Enable=true
  #   Group=kasm
  #
  # Sablier reads that section at the unit's FragmentPath, sees one instance in
  # group `kasm`, starts it on the first request and stops it when the session
  # expires. ExecStart blocks until KasmVNC answers: Sablier holds the request
  # (waiting page, refreshed every 5 s) instead of handing out a 502 while
  # Plasma boots.
  systemd.units."kasmvnc-sablier.service" = {
    # Raw text on purpose: Sablier reads the labels of the unit FILE itself
    # (FragmentPath - a drop-in is invisible to it), and nixpkgs' systemd.services
    # writes every `unitConfig` key into [Unit], so a nested
    # `unitConfig."X-Sablier" = { ... }` dies at eval with
    # "cannot coerce a set to a string: { Enable = "true"; Group = "kasm"; }"
    # (measured 05/12/2026). The section is the whole reason for this unit.
    text = ''
      [Unit]
      Description=Sablier door: start the KasmVNC desktop on first request, stop it when idle

      [X-Sablier]
      Enable=true
      Group=kasm

      [Service]
      Type=oneshot
      RemainAfterExit=yes
      TimeoutStartSec=120
      TimeoutStopSec=60
      ExecStart=${kasmDoorStart}
      ExecStop=${kasmDoorStop}
    '';
    # enable = true so the file really lands in /etc/systemd/system (with
    # enable = false nixpkgs replaces the unit with /dev/null, and Sablier has
    # nothing to read). Nothing pulls it in: there is no [Install] section and
    # no wantedBy, so it stays inactive until Sablier starts it.
    enable = true;
  };

  # Sablier's systemd provider lists the units LOADED IN MEMORY
  # (ListUnitsByPatterns): a unit that merely sits on disk is invisible to it,
  # the group is then unknown and the front answers `group kasm not found`.
  # `After=` from sablier-systemd.service (services/sablier, see the comment
  # there) pins the door in memory without starting it: it stays inactive,
  # which is the asleep state Sablier expects.

  services.sablier.systemdFrontedServices.kasm = {
    group = "kasm";
    unit = "kasmvnc-sablier.service";
    displayName = "Kasm desktop";
    # Publishes kasm.marcpartensky.com through the loopback router of the intra
    # proxy; the Pangolin resource itself points at the Sablier front (9080).
    publicHost = "kasm.marcpartensky.com";
    # An open KasmVNC tab holds a websocket, so the session does not expire
    # while it is open. Closing the tab = 15 min later the desktop (and
    # everything running in it, unsaved included) is stopped.
    # Kept at the 15m default on purpose: the intra route (`https://kasm`)
    # reaches KasmVNC directly and therefore never touches the Sablier front,
    # so the idle window is NOT refreshed by real use. A short duration would
    # stop the desktop in the middle of a session. A prelude change is picked
    # up by restarting kasmvnc.service, not by waiting for the door to expire.
    sessionDuration = "15m";
  };

  # Capi, the shell. Currently in the "dev on prod" mode: the door
  # forwards to the vite dev loop (services.capi.dev) on 5173, the working tree
  # itself, with no Sablier middleware and no waiting page. The k3s path
  # (target http://127.0.0.1:30913, wake = true) needs a published image in
  # /var/lib/capi and stays the mode to switch back to for a frozen launcher.
  services.sablier.kubernetesFrontedServices.capi = {
    displayName = "Capi";
    publicHost = "capi.marcpartensky.com";
    target = "http://127.0.0.1:5173";
    wake = false;
    # a launcher visit is short; 10 min of silence and the workload goes away again
    sessionDuration = "10m";
  };

  # Termix (SSH/server panel, termix.marcpartensky.com): k3s pod scaled to zero
  # by Sablier, replacing the rootless quadlet that held ~385 MB while closed.
  services.termix.enable = true;

  # ========================================================================
  # KASMVNC CHROME CDP - Chrome/Chromium with remote debugging for Playwright MCP
  # ========================================================================
  # Goal: SEE live what the automation does. A visible Chromium runs
  # in the Kasm desktop (viewable on 8443 on the LAN and kasm.marcpartensky.com on
  # the Internet), and the MCP attaches to it via --cdp-endpoint http://127.0.0.1:9222:
  # all Playwright actions then happen in THIS window.
  # CDP on loopback only (a reachable CDP port = total control of the
  # browser by anyone who reaches it, so never on the LAN or the Internet).
  services.kasmvnc.chrome-cdp = {
    enable = true;
    browser = "chromium";
    port = 9222;
    bindAddress = "127.0.0.1";
    profileDir = "/home/marc/chrome-cdp-profile";
    extraFlags = [
      "--no-first-run"
      "--no-default-browser-check"
      "--disable-background-networking"
      "--disable-translate"
      "--password-store=basic"
      "--disable-component-extensions-with-background-pages"
      "--disable-features=IsolateOrigins,site-per-process"
    ];
    openFirewall = false;
    exposePublic = false;
  };

  # /home/marc/.kasmpasswd: file in kasmvncpasswd format. Note,
  # kasmvncpasswd has NO -f option and refuses to run without a terminal
  # ("getpassword error: Inappropriate ioctl for device"); it reads the
  # password on stdin when given it twice. The activation therefore runs as
  # root, creates the file once, then hands it to marc. The password lives
  # in secrets/kasmvnc.yml (`sops -d secrets/kasmvnc.yml` to read it).
  # -w -o (write + owner) give marc a usable session: without a
  # permission field kasmvncserver announces "Users configured: marc (can only view)",
  # i.e. a read-only session. (Measurement: HTTP authentication passes
  # anyway without these flags, 200 with the right password and 401 with a
  # wrong one; a 401 on a correct password means the user
  # does not exist in the file, not that the flags are missing.)
  # Regeneration is driven by a hash of the secret: the file is
  # rewritten only if the password changed, otherwise each switch would restart the
  # current session for nothing (kasmvncserver only reads this file at startup,
  # so a secret change requires a restart). The final smoke test
  # logs ONLY the HTTP code, never the password.
  system.activationScripts.kasmvncPasswd = ''
    if [ -r /run/secrets/kasmvnc-password ]; then
      pw="$(cat /run/secrets/kasmvnc-password)"
      want="$(printf %s "$pw" | ${pkgs.coreutils}/bin/sha256sum | ${pkgs.coreutils}/bin/cut -d' ' -f1)"
      have="$(cat /var/lib/kasmvnc/password.sha256 2>/dev/null || true)"
      if [ "$want" != "$have" ]; then
        printf '%s\n%s\n' "$pw" "$pw" | ${config.services.kasmvnc.package}/bin/kasmvncpasswd -u marc -w -o /home/marc/.kasmpasswd || true
        chmod 600 /home/marc/.kasmpasswd 2>/dev/null || true
        chown marc:users /home/marc/.kasmpasswd 2>/dev/null || true
        install -d -m 0755 /var/lib/kasmvnc
        printf '%s' "$want" > /var/lib/kasmvnc/password.sha256
        ${pkgs.systemd}/bin/systemctl --user -M marc@.host reset-failed kasmvnc.service 2>/dev/null || true
        # try-restart, not restart: the desktop is on demand now, so it is
        # normally DOWN and a switch must not wake it (KasmVNC only reads this
        # file at startup, so a RUNNING desktop does have to be restarted).
        ${pkgs.systemd}/bin/systemctl --user -M marc@.host try-restart kasmvnc.service 2>/dev/null || true
        if ${pkgs.systemd}/bin/systemctl --user -M marc@.host is-active --quiet kasmvnc.service; then
          code="000"
          for i in 1 2 3 4 5 6 7 8 9 10; do
            code="$(${pkgs.curl}/bin/curl -sk -o /dev/null -w '%{http_code}' -u "marc:$pw" https://127.0.0.1:8443/ 2>/dev/null || true)"
            if [ "$code" = "200" ]; then break; fi
            sleep 2
          done
          echo "kasmvnc: password (re)generated, local authentication -> HTTP $code" >&2
        else
          echo "kasmvnc: password (re)generated, desktop asleep (on demand): not tested" >&2
        fi
      fi
      unset pw want have
    fi
  '';

  # ========================================================================
  # VAULT - Dev mode for rustguac (connection storage)
  # ========================================================================
  services.vault-rustguac = {
    enable = true;
    mode = "dev";
    address = "127.0.0.1";
    port = 8200;
    devRootToken = "/run/secrets/vault-rustguac-root-token";
    ui = true;
  };

  # ========================================================================
  # RUSTDESK - P2P Server (hbbs + hbbr)
  # ========================================================================
  # Actual ports of 1.1.16: hbbs 21115 (NAT test) / 21116 (ID, TCP+UDP) /
  # 21118 (websocket), hbbr 21117 (relay) / 21119 (websocket). Without -k, hbbs
  # generates its key pair in /var/lib/rustdesk (id_ed25519*).
  # NOTE: tower is behind residential NAT; these ports are useful only on
  # the LAN as long as nothing is redirected on the box (or via the VPS).
  services.rustdesk = {
    enable = true;
    hbbs = { enable = true; idPort = 21116; };
    hbbr = { enable = true; port = 21117; };
    openFirewall = true;
  };

  # ========================================================================
  # ANKI - headless MCP server (Anki + AnkiMCP addon)
  # ========================================================================
  # Headless Anki + AnkiMCP addon, exposed as MCP HTTP on loopback
  # (127.0.0.1:3141) and consumed by Hermes (mcpServers.anki). The collection
  # is the one of the "marc" account of the sync server anki.marcpartensky.com:
  # this service is one more client of it, like the Mac and the phone.
  # Nothing is opened in the firewall or exposed by newt (public exposure
  # possible later, with the http_api_key key, cf services/anki-mcp).
  services.anki-mcp.enable = true;

  # ========================================================================
  # MCP - filtered LAN access (clickable URLs from Hermes Desktop on the Mac)
  # ========================================================================
  # Republishes on tower's LAN address the three MCP HTTP endpoints that
  # listen on loopback. The firewall accepts only 192.168.1.48 (the Mac);
  # nothing is opened to the box or to Pangolin. The nextcloud-mcp,
  # arr-mcp and anki-mcp modules read `host` to build their MCP URL, so a
  # single value to change if the DHCP address moves.
  services.mcp-lan-access = {
    enable = true;
    host = "192.168.1.44";
    clientAddress = "192.168.1.48";
    endpoints = {
      anki = 3141;
      arrmcp = 6060;
    };
  };

  # ========================================================================
  # NGINX - local vhosts (TLS carried by Pangolin/newt, not by nginx here)
  # ========================================================================
  services.nginx.rustguac = {
    enable = true;
    domain = "guac.marcpartensky.com";
    upstream = "http://127.0.0.1:8089";
    acme = false;
    listenAddress = "127.0.0.1";
    listenPort = 8289;
  };

  services.nginx.kasmvnc = {
    enable = true;
    domain = "kasm.marcpartensky.com";
    upstream = "https://127.0.0.1:8443";
    acme = false;
    listenAddress = "127.0.0.1";
    listenPort = 8288;
  };

  # Themed AdGuard UI (Catppuccin Mocha + Lavender). AdGuard listens only on
  # 127.0.0.1:3000 and cannot load custom CSS: this vhost proxies and
  # injects the stylesheet into the HTML. No public exposure by default,
  # only loopback + mesh address (tailscale0 is trusted).
  services.nginx.adguardTheme = {
    enable = true;
    listenAddresses = [ "127.0.0.1" "100.64.0.3" ];
    listenPort = 3021;
  };

  # Public exposure via Pangolin (newt, site "tower"): kasm.marcpartensky.com
  # -> 127.0.0.1:8288, the local nginx vhost which goes back to https towards KasmVNC.
  # HTTP + SSO, like noVNC (vnc.marcpartensky.com): newt 1.12.4 is enough, Pangolin's
  # native VNC mode would require a connector > 1.13. Same schema
  # constraint as services/newt: this Pangolin expects `proxy-resources` + `protocol`
  # (`public-resources`/`mode` are silently ignored -> domain in 404).
  # The target is the SABLIER FRONT (9080), not the nginx vhost (8288): that
  # front is what wakes the desktop (middleware sablier-sd-kasm on router
  # kasm-pangolin) and then proxies the streaming websocket to 8288.
  # Healthcheck moved to Traefik's /ping, like cv: the "/" of the vhost wakes
  # the desktop, so a 30 s probe on it would keep Kasm awake all day (measured
  # 05/12/2026: Pinging kasm / at 30 s wakes any sleeping service of the group).
  # /ping is answered by Traefik itself, inside no router, so it wakes nothing.
  # A target with healthcheck disabled ends up dropped from the server list
  # once its (stale) state is unhealthy -> "no available server".
  services.newt.blueprint.proxy-resources.kasm = {
    name = "kasm";
    protocol = "http";
    full-domain = "kasm.marcpartensky.com";
    auth.sso-enabled = true;
    auth.auto-login-idp = 1; # idp 1 = Zitadel
    targets = [
      {
        hostname = "127.0.0.1";
        port = config.services.sablier.front.port;
        method = "http";
        healthcheck = {
          enabled = true;
          hostname = "127.0.0.1";
          port = config.services.sablier.front.port;
          path = "/ping";
          scheme = "http";
          mode = "http";
          method = "GET";
          interval = 30;
          unhealthy-interval = 30;
          timeout = 5;
          healthy-threshold = 1;
          unhealthy-threshold = 3;
        };
      }
    ];
  };

  # ========================================================================
  # SECRETS (sops-nix)
  # ========================================================================
  sops.secrets = {
    # Read by the vault service (User=vault): owner root + 0400 made the
    # file unreadable for it, so `vault server -dev` exited with EACCES.
    vault-rustguac-root-token = {
      sopsFile = ../../secrets/tower.yml;
      owner = "vault";
      mode = "0400";
    };
    # Read by the rustguac service itself (User=rustguac).
    rustguac-oidc-client-secret = {
      sopsFile = ../../secrets/tower.yml;
      owner = "rustguac";
      mode = "0400";
    };
    kasmvnc-cert-pem = {
      sopsFile = ../../secrets/tower.yml;
      owner = "marc";
      mode = "0400";
    };
    kasmvnc-key-pem = {
      sopsFile = ../../secrets/tower.yml;
      owner = "marc";
      mode = "0400";
    };
    # KasmVNC password (web login), read by the activation script on the root side.
    kasmvnc-password = {
      sopsFile = ../../secrets/kasmvnc.yml;
      owner = "root";
      mode = "0400";
    };
    # VNC password of the TightVNC server mirroring Hugues's PC console. Read by
    # marc's KasmVNC session (the TigerVNC viewer is started by the xstartup
    # prelude, as marc) and by nothing else: hence owner marc.
    hugues-vnc = {
      sopsFile = ../../secrets/hugues.yml;
      key = "vnc_password";
      owner = "marc";
      mode = "0400";
    };
    # "pangolin/api_key": deliberately absent, the key does not exist in
    # secrets/common.yml (declaring it makes the whole switch fail with
    # "the key 'pangolin' cannot be found"). See services/hermes/default.nix.
  };

  # User lingering for the KasmVNC systemd user service
  users.users.marc.linger = true;
  users.users.marc.extraGroups = [ "audio" ];

  # ========================================================================
  # WAYDROID - Android LineageOS in a container (test).
  # Kernel 6.18.54 already with ANDROID_BINDER_IPC/BINDERFS/MEMFD_CREATE -> no
  # out-of-tree module, no reboot. The waydroid-container service fails
  # cleanly as long as `waydroid init` (root, downloads ~1.2 GB of images) has
  # not been run once, then starts at the next switch or on restart.
  #
  # package = waydroid-nftables MANDATORY: tower's kernel does not have the
  # iptables (legacy) modules (netfilter in nf_tables only), so the
  # waydroid-net.sh of the standard package exits with
  #   "iptables (legacy): can't initialize iptables table `nat'"
  # and the session never starts. The nftables variant uses nft.
  # ========================================================================
  # WAYDROID: DISABLED on 2026-11-13 at marc's request.
  # Measured reason: the Android container runs permanently for the capture
  # lab and its AOT compiler (dex2oat) takes up to 7.5 cores out of 16 on
  # each app update / background maintenance task (Android believes it is
  # always idle on AC power in a container, so it optimizes everything).
  # No apk installed on 13/11, so it is indeed the background maintenance, not an
  # installation. To turn it back on: set enable to true (the
  # android-capture and cage-waydroid labs reconnect on their own via waydroid0).
  # WAYDROID: DISABLED AGAIN on 2026-11-28 at marc's explicit request:
  # "ne lance que waydroid si je te le demande explicitement, je veux qu'il soit down".
  # The 14/11 demo (NY Waterway) is over. Same measured reason as 13/11: the
  # Android container runs permanently and its AOT compiler (dex2oat) takes up to
  # 7.5 cores out of 16 on each app update / background maintenance task (Android
  # believes it is always idle on AC power in a container, so it optimizes
  # everything). Re-measured just before the 28/11 stop: load average 46 on a
  # 16-core machine, system_server + GMS on top of the CPU.
  # NOTHING brings it back on its own: only `enable = true` + a rebuild does
  # (cage-waydroid, novnc-waydroid and the android-capture waydroid target are
  # gated on this option, see services/cage-waydroid and services/android-capture).
  virtualisation.waydroid = {
    enable = false;
    package = pkgs.waydroid-nftables;
  };

  # hermes must be able to read the logs (including marc's user units,
  # e.g. kasmvnc): without it, no diagnosis possible without root, and sudo
  # is only authorized for nixos-rebuild.
  users.users.hermes.extraGroups = [ "systemd-journal" ];

  # TEMPORARY: one-shot root executor for the agent (USB disk maintenance).
  systemd.paths.hermes-once3 = {
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathExists = "/var/lib/hermes/once3/action";
  };
  systemd.services.hermes-once3 = {
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "/run/current-system/sw/bin/bash /var/lib/hermes/once3/run.sh";
      RuntimeMaxSec = "10800";
      TimeoutStopSec = "120";
    };
    startLimitIntervalSec = 0;
    startLimitBurst = 0;
  };


  # ========================================================================
  # WIREGUARD CLIENT - tower peer of the VPS anywhere (hub-and-spoke wg1)
  # ========================================================================
  # tower has no useful inbound exposure (residential NAT + public IP
  # dynamic): it therefore joins as a CLIENT the VPS's wg1 (10.100.0.1/24) and there
  # takes 10.100.0.3. From the VPS: `ssh marc@10.100.0.3` (alias `tower` in
  # modules/home/ssh). The Mac is the other peer (10.100.0.2) and goes through the same
  # hub. No port to open on tower: wg-quick keeps an ephemeral source
  # socket and conntrack follows the response. persistentKeepalive maintains the
  # NAT translation, so the VPS can reach tower at any time.
  #   - allowedIPs = 10.100.0.0/24: only the VPN network goes through the tunnel,
  #     tower's Internet traffic stays on the local connection.
  #   - Private key in secrets/wireguard.yml (sops, tower recipient), public
  #     key declared as a peer on the VPS side (services/wireguard/default.nix).
  # ========================================================================
  networking.wg-quick.interfaces = lib.mkIf wgClientEnable {
    wg1 = {
      address = [ "10.100.0.3/32" ];
      # Private key of the tower client. Create the sops secret before enabling.
      # The path is resolved by sops-nix from secrets/tower.yml.
      privateKeyFile = config.sops.secrets."wireguard/tower_private_key".path;
      peers = [
        {
          # Public key of the VPS wireguard server (anywhere / RackNerd)
          publicKey = "dsOBj2AfqF7YQ1JTGfYjlFse5sFZzwudOBiEMDLAzhU=";
          endpoint = "104.129.12.158:443";
          # Only the private VPN network is routed through the tunnel;
          # tower's internet traffic stays on the local connection.
          allowedIPs = [ "10.100.0.0/24" ];
          persistentKeepalive = 25;
        }
      ];
    };
  };

  # Private key of the tower peer. Dedicated sops file (tower recipient) so as not
  # to touch tower.yml: `sops secrets/wireguard.yml` for rotation.
  sops.secrets."wireguard/tower_private_key" = lib.mkIf wgClientEnable {
    sopsFile = ../../secrets/wireguard.yml;
    owner = "root";
    group = "root";
    mode = "0400";
  };
  # No UDP port to open: wg-quick in client mode does not listen on a fixed port.

  # ========================================================================
  # SUBNET: tower routes the LAN 192.168.1.0/24 into wg1
  # ========================================================================
  # Without it, the VPS (10.100.0.1) can only reach tower in the tunnel:
  # the Steam Deck and the rest of the LAN stay invisible from rack. tower
  # therefore acts as router for its LAN, with MASQUERADE wg1 -> wlan0 (the hosts of
  # the LAN have no return route to 10.100.0.0/24, so we go out with tower's
  # LAN IP, 192.168.1.44). The tower peer on the VPS side must declare
  # 192.168.1.0/24 in its allowedIPs so that the VPS routes the LAN to it.
  # Assumed side effect: any wg1 peer (the Mac, the VPS) can reach the LAN.
  boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
  networking.nat = {
    enable = true;
    internalInterfaces = [ "wg1" ];
    externalInterface = "wlan0";
  };

  # ========================================================================
  # MONERO MINER - sleep / Nextcloud work schedule
  # ========================================================================
  sops.secrets."monero/wallet" = {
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

  services.monero-miner = {
    # Mining stopped on 30/11/2026 (marc: "retire tout le xmrig, je veux plus
    # m'en servir"). The module stays imported so the option keeps working, but
    # nothing is defined while it is off: no XMRig unit, no scheduler, no
    # thermal guard. Setting this back to true is all it takes.
    enable = false;
    walletFile = config.sops.secrets."monero/wallet".path;
    pool = "gulf.moneroocean.stream:10008";
    tls = false;
    threads = 8;
    cpuQuota = 800;
    rigId = "tower";
    thermalGuard.enable = true;
    thermalGuard.maxTemperature = 88;
    thermalGuard.resumeTemperature = 82;
    schedule.enable = true;
    calendar.enable = true;
    calendar.userFile = config.sops.secrets."monero/nextcloud-user".path;
    calendar.passwordFile = config.sops.secrets."monero/nextcloud-password".path;
    calendar.calendars = [ "sg" ];
  };

  # ========================================================================

  # -- Single MCP server --------------------------------------------------
  # One single process for all the home servers. The daemon starts alongside
  # the old stdio wiring: as long as hermes' mcpServers point at
  # the commands, nothing changes for the tools. Switching a session
  # amounts to replacing its entries with the URL http://127.0.0.1:4780/mcp.
  #
  # The listed servers must expose a FastMCP object (`mcp`, `app` or
  # `server`). The three hand-made ones (arena-elo, username-recon, roku,
  # androidtv) do not have one and stay in stdio as long as they are not
  # converted.
  # Termix API key for the agent (termix MCP, mounted by the mcp-host
  # below). Created in the panel: technical account "hermes-agent",
  # marc account, admin, no expiration. Gives NO machine access beyond
  # what Termix already holds: the API cannot read a password
  # stored via our tools, and SSH execution goes through the panel's
  # credentials (the "tower" host is in authType=key without credential, so
  # SSH_AUTH_FAILED as long as no key is deposited in Termix).
  sops.secrets."termix_api_key" = {
    sopsFile = ../../secrets/termix.yml;
    owner = "hermes";
    mode = "0400";
  };

  # partiful existed only in config.yaml at runtime (its run.sh lives under
  # ~/.hermes/mcp), so the daemon could not take it over: `stdioServers`
  # requires a nix-declared entry and the eval died on `attribute 'partiful'
  # missing`. Each Hermes backend therefore spawned its own copy (measured
  # 02/12/2026: ~56 MB per backend, four of them). Declared here, the daemon
  # owns it and the Hermes entry is turned off by the takeover script.
  # fin is left in config.yaml on purpose: it carries FIN_DATABASE_URL, a
  # secret that does not belong in the nix store; it is already `lazy: true`
  # in Hermes, so it costs nothing at rest.
  services.hermes-agent.mcpServers.partiful = {
    command = "/var/lib/hermes/.hermes/mcp/partiful/run.sh";
  };

  # Outlook MCP: the MSA mailbox (outlook_74C91A641C218FFB@outlook.com) read
  # through the OWA SPA refresh token harvested from the Mac's Chrome
  # (~/.hermes/secrets/msal-rt.json, rotated on every refresh, 24 h access
  # tokens). No app registration, no password. READ-ONLY in practice: the token
  # carries no Mail.Send (SendMail -> 403) and consumer REST v2.0 exposes no
  # InboxRules, so filtering stays client-side ($search / IsRead). Declared
  # here rather than only in config.yaml so the single MCP host owns it
  # (stdioServers below); the code lives in ~/.hermes/ms-mcp, same as partiful.
  services.hermes-agent.mcpServers.outlook = {
    command = "${pkgs.python3}/bin/python3";
    args = [ "/var/lib/hermes/.hermes/ms-mcp/mcp_server.py" ];
    timeout = 60;
  };

  # The token run.sh cats was never installed: `partiful_refresh_token` already
  # lives in secrets/hermes-local.yml, but nothing rendered it, so the child
  # died on a missing file and the daemon masked it ("child exited", 0 tool
  # served, measured 11/12/2026). Installed AT the path the wrapper reads, the
  # same pattern as the other hermes-local secrets above.
  sops.secrets."partiful/refresh-token" = {
    key = "partiful_refresh_token";
    sopsFile = ../../secrets/hermes-local.yml;
    path = "/var/lib/hermes/.hermes/partiful-refresh-token";
    owner = "hermes";
    group = "hermes";
    mode = "0400";
  };

  # Every MCP server that is not needed at turn one starts on its first tool
  # call instead of at session start (`lazy: true`, cf. the option's comment in
  # services/hermes/default.nix for the measured connect costs). This is the
  # process-side twin of the mcp-host sablier: the daemon reaps idle stdio
  # children, this stops the per-backend connection stampede.
  #
  # Names are limited to servers whose schema cache is COMPLETE (verified
  # 05/12/2026 with `hermes mcp test`: nextcloud 154, hermes-tools 377,
  # arrmcp 36, btsh 11, tts 8, anki 61, fin 6 - all identical to the cache).
  # fin is already `lazy: true` in config.yaml (it carries its secret); it is
  # listed anyway so the intent is written down.
  services.hermes.lazyMcpServers = [
    "anki"
    "arrmcp"
    "btsh"
    "fin"
    "hermes-tools"
    # outlook: read-only Outlook REST client, 4 tools, one network call per
    # tool; nothing needs it at turn one.
    "outlook"
    # instacart: remote Streamable HTTP, 2 tools, no credential needed for
    # `tools/list`; lazy keeps it out of the session-start connect path.
    "instacart"
    "nextcloud"
    "tts"
  ];

  # chrome-mac: the Chrome extension bridge of the Mac, reached through the
  # mac-mcp-chrome-tunnel loopback. Measured 05/12/2026: no schema cache entry
  # (so `lazy` cannot apply, it would fall back to eager) and the connect
  # FAILS after 27 s because the bridge is not running. A dead peer that every
  # session pays for is worth less than the line it takes to re-enable it:
  # set `enabled = true` here and open one live `hermes mcp test` to fill the
  # cache before adding it to lazyMcpServers.
  services.hermes-agent.mcpServers.chrome-mac.enabled = false;

  # Instacart Developer Platform MCP (remote, Streamable HTTP), the OFFICIAL
  # server: two tools only, `create-recipe` and `create-shopping-list`. It does
  # NOT search products, read prices or fill a cart: it returns a page on
  # Instacart Marketplace where a human picks the store and checks out.
  #
  # Reachability measured 07/12/2026: `initialize` and `tools/list` answer 200
  # with NO credential, a tool call answers 401 `Unauthorized`, so the entry
  # below works as declared. The API key is the blocker: Instacart gates it
  # behind the IDP application, and its developers page said the same day
  # "We are currently not accepting new applications. There is no waitlist
  # available at this time" (company.instacart.com/business/developers).
  # Nothing to buy or configure until that reopens.
  #
  # When a key exists (`keys.<hex>`, shown ONCE in the developer dashboard,
  # Development or Production), three things to add:
  #   1. secrets/instacart.yml (dotenv value `INSTACART_API_KEY=keys...`),
  #      sops.secrets."hermes_instacart_env" pointing at it with owner hermes,
  #      and its path appended to services.hermes-agent.environmentFiles
  #      (that list is concatenated into $HERMES_HOME/.env, which is where the
  #      Hermes process reads the variable).
  #   2. headers.Authorization = "Bearer \${INSTACART_API_KEY}"; in the entry
  #      below. The placeholder must reach config.yaml LITERALLY: Hermes
  #      interpolates it at connect time and FAILS CLOSED (naming the
  #      variable) when it is unset, so do not add the header before the
  #      secret exists.
  #   3. url: a Development key talks to https://mcp.dev.instacart.tools/mcp,
  #      a Production key to the URL below.
  services.hermes-agent.mcpServers.instacart = {
    url = "https://mcp.instacart.com/mcp";
    timeout = 120;
  };

  services.mcp-host = {
    # PYTHON RUNTIME DISABLED (06/12/2026): the Rust host declared right below
    # (`services.mcp-host-rs`) serves the same list over streamable HTTP and
    # holds ~24 MB at rest instead of ~225 MB. This block remains the single
    # source of truth for WHAT is hosted (stdioServers, servers, env, cache
    # knobs): the Rust module reads those options even when this daemon is off,
    # and switching enable/hermesGateway/hostHermesStdio back is the rollback.
    enable = false;
    # Hermes takeover moved to the Rust host below.
    hermesGateway = false;
    # Support for stdio servers: the Rust host proxies them all.
    hostHermesStdio = false;
    # The 15 stdio servers actually declared in the conf (measurement of
    # 2026-11-21). The manifest is generated from their Hermes entries,
    # so command, args and env are not duplicated here: only the name is.
    stdioServers = [
      "amazon"
      "arena-elo"
      "bank"
      "garage"
      "gitea"
      "github"
      "hinge"
      "iprep"
      "openrouter"
      "phonerep"
      "share"
      "shlink"
      "stalwart"
      "username-recon"
      "wise"
      # Added 02/12/2026: codeberg was still spawned once per backend. It is
      # declared in services/codeberg-mcp (typed mcpServers), so the daemon can
      # own it like the fifteen above. partiful and apis-io are now declared in
      # nix too (partiful just above, apis-io in services/apis-io-mcp), which
      # is what lets them join this list: before, they only existed in
      # config.yaml and the eval failed on `attribute 'partiful' missing`.
      "codeberg"
      "apis-io"
      "partiful"
      # Outlook (MSA mailbox), declared just above; read-only REST v2.0 client.
      "outlook"
      # MAC address lookup (services/hermes/default.nix, mcpServers.macrep).
      "macrep"
    ];
    # Ghost entries measured on 2026-11-21: declared nowhere in the
    # conf (modules commented out in services/default.nix), but still in
    # config.yaml, so relaunched by each session. They are turned off, not
    # deleted: their config stays in the file, a redeclaration turns them
    # back on. They must be removed from here if one becomes useful again.
    staleStdioServers = [
      "app-publish"
      # "enable-banking" was here until 12/12/2026: the module is imported again
      # (services/default.nix) and the app is registered, so the server is live.
      "firefox"
      "firefox-mac"
      "gocardless"
      "nixos"
      "qbittorrent"
      "roku"
      "simplefin"
      "taskq"
      "zitadel"
      # Same category (declared nowhere in the conf, present in
      # config.yaml so relaunched by each session), measurement of 2026-11-25:
      #   - luma and stripe: OAuth not configured in a non-
      #     interactive environment -> "MCP OAuth setup failed", 4 attempts per session
      #     each, for two servers never called (0 call in the 4
      #     agent.log* logs);
      # Turned off, not deleted: the config stays in the file, removing the
      # name from here turns them back on.
      "luma"
      "stripe"
    ];
    # Beeper given up for good (2026-11-24): entry removed from
    # config.yaml on each activation, not just turned off.
    # `mcp-host` (2026-12-02): orphan URL entry pointing at the Rust host on
    # 127.0.0.1:18090, added at runtime by the 21/11 migration and still merged
    # into config.yaml. It exposed 482 tools, including the thirteen servers this
    # file deliberately turns off (hinge, iprep, phonerep...), on top of the 325
    # of the declarative daemon: one fleet too many. The Rust host keeps its Nix
    # module (imported, enable = false) if we ever want it back.
    purgedServers = ["beeper" "mcp-host"];
    # The mounted servers read their configuration at import and share a
    # single environment: it is the union of what each stdio entry received.
    env = {
      SHORTURL_STATE_DIR = "/var/lib/hermes/.local/state/shorturl-mcp";
      SHORTURL_TIMEOUT = "25";
      BEEF_URL = "http://127.0.0.1:3010";
      BEEF_API_TOKEN_FILE = config.sops.secrets.beef_api_token.path;
      BEEF_PUBLIC_HOST_FILE = "/var/lib/beef/public-host";
      MEETUP_API_URL = "https://api.meetup.com/gql-ext";
      MEETUP_TOKEN_FILE = "/run/secrets/meetup_oauth_token";
      IBKR_FLEX_ENV_FILE = config.sops.templates."ibkr-flex.env".path;
      PANGOLIN_BASE_URL = "https://api.marcpartensky.com/v1";
      PANGOLIN_API_KEY_FILE = config.sops.secrets."pangolin_api_key".path;
      # Bedroom Roku TV (ECP). Served by the same daemon as the others.
      ROKU_URL = "http://192.168.1.167:8060";
      # Termix panel (rootless hermes quadlet, loopback). The key travels via
      # a sops file: never in a module env, which ends up in the store.
      TERMIX_URL = "http://127.0.0.1:9160";
      TERMIX_API_KEY_FILE = config.sops.secrets."termix_api_key".path;
    };
    servers = {
      # shlink is no longer mounted here: Rust port in stdio, declared by
      # services/shlink-mcp (namespace mcp__shlink__*). Its old
      # SHLINK_* variables therefore left env, nobody reads them anymore.
      shorturl = ../../services/shorturl-mcp/server.py;
      beef = ../../services/beef-mcp/server.py;
      meetup = ../../services/meetup-mcp/meetup_mcp.py;
      mac = ../../services/mac-mcp/mac-mcp.py;
      ibkr = ../../services/ibkr-mcp/ibkr_flex.py;
      pangolin = ../../services/hermes/pangolin-mcp.py;
      roku = ../../services/roku-mcp.py;
      # Inventory, state, audit and SSH execution through the Termix panel.
      termix = ../../services/termix-mcp/termix_mcp.py;
    };
  };

  # -- Single MCP host, RUST runtime (06/12/2026) -------------------------
  # Same idea as the Python daemon above (one owner per stdio server, children
  # spawned on the first call and reaped after `idleTimeoutSeconds`), with a
  # runtime that costs ~24 MB at rest instead of ~225 MB. Measured 06/12/2026
  # before switching: the vendored binary mounted 30/31 servers and 382 tools
  # (the 31st is codeberg, broken at the source, same as under the Python host),
  # and `hermes mcp test` listed them over streamable HTTP - which the old
  # comment in services/hermes claimed impossible; that was true of an older
  # Hermes build, not of the current one.
  #
  # The 8 hand-written `.py` servers and the 5 hot modules run as stdio children
  # through mcp/stdio_runner.py: the Rust host has no in-process mounting. A hot
  # module edit is picked up at the next respawn (the reap makes that free).
  services.mcp-host-rs = {
    enable = true;
    takeover = true;
    hotModules = [
      "adguard"
      "costco_sameday"
      # paperclip: the REST API of the Paperclip app (loopback board, no token).
      # Its own official MCP (/mcp/paperclip) exposes 11 task-level tools and
      # its OAuth endpoints sit behind the Pangolin SSO door, so this module is
      # the only way to reach agents, runs, logs, approvals and routines.
      "paperclip"
      "sycophancy"
      "transport"
      "ucpa"
    ];
    # nextcloud-mcp-server speaks MCP over stdin when started with
    # `run --transport stdio` (verified 06/12/2026: initialize OK, serverInfo
    # Nextcloud MCP 0.211.1). As a child of the host it only exists while it is
    # used: the container is created by `podman run` and removed by `--rm` when
    # the child is reaped or killed (verified: SIGKILL on the podman client
    # closes the container's stdin, the server exits, `--rm` cleans up).
    # 200 MB at rest instead of an always-on quadlet.
    extraServers.nextcloud = {
      command = "${pkgs.podman}/bin/podman";
      args = [
        "run"
        "-i"
        "--rm"
        "--name"
        "nextcloud-mcp-stdio"
        "--network"
        "host"
        "--env-file"
        "/run/secrets/nextcloud_mcp_env"
        "-e"
        "NEXTCLOUD_HOST=http://127.0.0.1:8083"
        "-e"
        "MCP_DEPLOYMENT_MODE=single_user_basic"
        "--entrypoint"
        "/opt/venv/bin/nextcloud-mcp-server"
        "ghcr.io/cbcoutinho/nextcloud-mcp-server:latest"
        "run"
        "--transport"
        "stdio"
      ];
    };
  };

  # -- Container migration guard -------------------------------
  # The four containers below were MOVED OUT of the host conf (blocks
  # virtualisation.oci-containers removed, cf. services/quadlets/containers.nix). A
  # switch deletes them, so the podman quadlet must exist BEFORE. This
  # assertion turns a switch that would break four services into an explicit
  # eval failure, including for another session that would switch tower
  # without knowing where the migration stands.
  #
  # WHY NO MORE builtins.pathExists: in PURE evaluation (pure-eval
  # policy, and `just nixos` no longer has --impure), pathExists on a path
  # outside the store ALWAYS returns false. Measured on 2026-11-14: the guard blocked
  # the switch indefinitely while the four quadlets did exist
  # (nix eval --expr 'builtins.pathExists "/var/lib/.../aonsoku.container"'
  # = false in pure, true in impure). A guard that cannot read the disk
  # has only two honest forms: be false, or read the repo.
  #
  # It therefore reads the repo: each name must have a `migrated = true` entry
  # in services/quadlets/containers.nix, that is, a quadlet written and its takeover
  # done at the time the oci-containers block was removed. Assumed limitation: it
  # proves the replacement is DECLARED in the repo, not that it is rendered on
  # the machine. The real verification is after the switch:
  #   systemctl --user is-active aonsoku arr-mcp shlink-web-client
  # (rootless hermes quadlets, podman generator + linger). Failing that, render them:
  #   services/quadlets/render.sh <name>   then  systemctl --user start <name>
  assertions = let
    containers = import ../../services/quadlets/containers.nix;
  in
    map (name: {
      assertion = (containers ? ${name}) && (containers.${name}.migrated or false);
      message = ''
        The container ${name} is no longer declared in the NixOS conf (the
        oci-containers block removed) and services/quadlets/containers.nix does not mark it
        `migrated = true`: the switch would remove its unit without a replacement.
        Write the quadlet (services/quadlets/render.sh ${name}) and set migrated to true
        in services/quadlets/containers.nix BEFORE this switch.
      '';
    }) [ "aonsoku" "arr-mcp" "shlink-web-client" ];

  # -- External disks (NTFS) ---------------------------------------------
  # Verified on 2026-11-15: udiskie did try to mount the external NTFS
  # disk and failed ("wrong fs type, bad option, bad superblock"); the
  # message "install ntfs-3g" is misleading, udisks 2.11.2 already embeds
  # ntfs3g in its private PATH (/nix/store/*-ntfs3g-2026.7.7/bin). What
  # is missing is the system exposure of the helper: "ntfs" adds pkgs.ntfs3g to
  # system.fsPackages, so mount.ntfs-3g exists for mount and for the
  # .mount units, not just for the udisks daemon.
  boot.supportedFilesystems = [ "ntfs" ];

  # Toshiba MQ01ABB200 2 TB external disk, NTFS "Disque 1".
  # Mounted READ/WRITE via ntfs-3g (FUSE). The kernel ntfs3 driver
  # refuses this volume ("wrong fs type, bad option, bad superblock"), and the
  # volume is NOT dirty (ntfs-3g reports no "unclean file system"),
  # so ntfs-3g in rw is safe: it refuses rw itself if the volume is
  # hibernated or marked dirty, so the unit fails cleanly with nofail.
  # nofail + device-timeout: its absence never blocks boot.
  fileSystems."/mnt/disque1" = {
    device = "/dev/disk/by-uuid/748EFC2E8EFBE690";
    fsType = "ntfs-3g";
    options = [ "rw" "nofail" "x-systemd.device-timeout=10" ];
  };

  # Tvshows moved to that disk on 2026-12-09 to get 109 G back on the pool
  # (tower was at 95 % CAP). A BIND mount, not a new library path: Jellyfin,
  # Sonarr and every other consumer keep reading /srv/media/tvshows, and the
  # k3s hostPath of /srv/media carries the submount into the pod. Temporary
  # ("en attendant"): removing this block and rsyncing the tree back is enough.
  # nofail: the disk is a USB enclosure, its absence must not block boot; the
  # path is then simply an empty folder.
  fileSystems."/srv/media/tvshows" = {
    device = "/mnt/disque1/tvshows";
    fsType = "none";
    options = [ "bind" "nofail" "x-systemd.requires-mounts-for=/mnt/disque1" ];
  };

  # ========================================================================
}
