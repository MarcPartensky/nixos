# services/hermes-mobile/default.nix
# Backend of the "Hermes Mobile" mobile app (F-Droid, com.m57.hermescontrol):
# `hermes serve --isolated` on tower's DEFAULT profile, so the SAME agent
# as the Matrix gateway (hermes-agent), the dashboard (hermes-dashboard) and the
# desktop sessions. This module replaces the old backend on the isolated
# "pocket" profile (services/hermes-pocket): the mobile app now sees
# the history, memory, skills and model of the default profile instead of
# a separate profile.
#
# Chain: Pangolin (hermes-mobile.marcpartensky.com, SSO DISABLED)
#          -> newt (site tower)
#          -> 127.0.0.1:9129 (nginx, rewrites Host: 127.0.0.1:9119)
#          -> 127.0.0.1:9119 (hermes serve --isolated, HERMES_HOME default).
#
# Why --isolated: the machine's "unified" server is already the dashboard's
# (127.0.0.1:9120). Without --isolated, `hermes serve` refuses to start
# (exit 78, "this host is already served by PID ..."). --isolated creates a dedicated
# backend, as Hermes Desktop does for its SSH connections. Several backends
# on the same state.db are normal: this is already the case for the gateway, the dashboard
# and the desktop's SSH backends.
#
# Native auth gate ACTIVE: mobile-serve.env (0600, off the nix store) declares
# HERMES_DASHBOARD_PUBLIC_URL=https://hermes-mobile.marcpartensky.com +
# HERMES_DASHBOARD_BASIC_AUTH_*; a non-loopback public_url engages
# auth_required=true even on a loopback bind (upstream doctrine). Without this
# gate, the headless server would serve the root page with
# window.__HERMES_SESSION_TOKEN__ in clear behind a Pangolin resource without
# SSO: session token leak (incident of 19/10/2026, cf. pocket history).
#
# Client flow ("Hermes Mobile" F-Droid app, Username & Password mode):
# POST /auth/password-login (basic provider, credentials in mobile-serve.env)
# -> session cookies -> POST /api/auth/ws-ticket
# -> ws(s)://<domain>/api/ws?ticket=<ticket> (single use, TTL 30 s).
#
# Never open 9119 or 9129 on the firewall: the server exposes the agent's
# full API (tools, files, terminal); the auth gate protects access.
{
  config,
  lib,
  pkgs,
  ...
}: let
  # "Hermes vocal" page: duplex web client (VAD + barge-in) served by the same
  # domain as the mobile app, so same-origin with the auth gate (cookies)
  # and the WebSocket. Cf. voice.html.
  voicePage = pkgs.runCommandLocal "hermes-voice-page" {} ''
    mkdir -p $out
    cp ${./voice.html} $out/voice.html
  '';

  # Voice settings service (engine, voice, speed, pitch) + preview
  # synthesis, proxied under /voice/api/ (same origin as the page, so cookies).
  voiceSettingsPort = 9134;
  voiceSettingsState = "/var/lib/hermes/.hermes/voice-settings.json";
  # Interpreter = Hermes's sealed venv (edge-tts 7.3.x is in it). nixpkgs's
  # edge-tts (7.2.8) is rejected by the Microsoft service: 403 "Invalid
  # response status" on the websocket, so the version matters.
  voiceSettingsPython = "${config.services.hermes-agent.package.hermesVenv}/bin/python3";
  voiceSettingsScript = pkgs.writeText "hermes-voice-settings.py"
    (builtins.readFile ./voice-settings.py);

  # Default profile: /var/lib/hermes/.hermes (Nix-managed config, .managed
  # marker written by the NixOS activation, so config writes from the
  # app are refused as from the dashboard).
  profileDir = "/var/lib/hermes/.hermes";
  backendPort = 9119;
  proxyPort = 9129;
  backendUrl = "http://127.0.0.1:${toString backendPort}";
  backendHost = "127.0.0.1:${toString backendPort}";
in {
  systemd.services.hermes-mobile-serve = {
    # A NixOS rebuild must not cut this server: the mobile sessions
    # live inside it. The new config applies at the next startup.
    restartIfChanged = false;
    description = "Hermes serve (default profile): backend of the Hermes Mobile app";
    # NOT wantedBy multi-user: the Sablier door (hermes-mobile-door) owns the
    # lifecycle now, and hermes-mobile-door-watch starts/stops this unit with
    # it. At boot the door exists but is closed, so the agent server stays off
    # (it used to hold 25-30 % of a core all day) until the first request.
    after = ["network.target"];
    serviceConfig = {
      User = config.services.hermes-agent.user;
      Group = config.services.hermes-agent.group;

      # Same treatment as hermes-agent and hermes-backend: without this line
      # the unit lives in system.slice at weight 100, on the 16 threads, on
      # par with marc's desktop. Measured on 12/11/2026: 37 % of a core
      # continuously with a session open at 2 messages, while the
      # machine was in full swap. hermes.slice confines it to the reserved
      # threads (12-13, weight 2000) like the rest of the Hermes stack.
      Slice = "hermes.slice";

      # same cwd as the app's original session (cf. the project README)
      WorkingDirectory = "/var/lib/hermes/workspace";

      # HERMES_HOME = default profile, and --isolated so as not to
      # conflict with the dashboard's machine backend.
      Environment = [
        "HERMES_HOME=${profileDir}"
        "HERMES_REAL_HOME=/var/lib/hermes"
      ];

      # .env = provider keys of the default profile; mobile-serve.env = auth
      # gate settings (public_url, basic auth). Both off the nix store.
      EnvironmentFile = [
        "${profileDir}/.env"
        "${profileDir}/mobile-serve.env"
      ];

      # Single backend for every human client (02/12/2026): without --isolated
      # this is the machine-level server, the one the Desktop attaches to as a
      # remote gateway and the one the phone reaches through Pangolin. With
      # --isolated each window/profile got its own dedicated server instead,
      # which is exactly how tower ended up running five of them.
      ExecStart = "${config.services.hermes-agent.package}/bin/hermes serve --port ${toString backendPort} --host 127.0.0.1";

      Restart = "on-failure";
      RestartSec = 5;
    };
  };

  # ---- Sablier: the agent server only runs on demand ----------------------
  # Sablier (services/sablier) drives CONTAINERS; `hermes serve` is a systemd
  # unit, not a container. So the container is the DOOR (an alpine `sleep
  # infinity` whose only meaningful state is "open"), and
  # hermes-mobile-door-watch turns that state into start/stop of
  # hermes-mobile-serve. The door carries a healthcheck on the server itself,
  # so Sablier only forwards a request once the agent server answers: a cold
  # start shows the waiting page instead of a 502.
  #
  # Trade-off, stated honestly: a non-browser client (the F-Droid app, the
  # macOS Desktop attached as a remote gateway) does not read the Sablier
  # waiting page. After `sessionDuration` without traffic the first call of a
  # native client fails; the retry lands on the started server.
  systemd.services.hermes-mobile-door = {
    description = "Sablier door container of Hermes Mobile (created, never run by systemd)";
    wantedBy = ["multi-user.target"];
    wants = ["network-online.target"];
    after = ["network-online.target" "podman.service"];
    path = [pkgs.podman];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      # Busybox wget in the alpine image: 200 on /api/status once the auth
      # gate is up. --network=host so 127.0.0.1:9119 is the host's server.
      # 2 s instead of podman's 30 s default: Sablier polls this health to
      # decide when the waiting page can hand over, and a 30 s interval
      # would make every cold start feel broken.
    };
    script = ''
      set -eu
      podman pull --quiet docker.io/library/alpine:3.22 ||
        echo "hermes-mobile-door: image pull failed, keeping the local copy"
      podman rm --force hermes-mobile-door >/dev/null 2>&1 || true
      podman create \
        --name hermes-mobile-door \
        --log-driver=journald \
        --network=host \
        --label sablier.enable=true \
        --label sablier.group=hermes-mobile \
        --health-cmd 'wget -q -T 3 -O /dev/null http://127.0.0.1:9119/api/status' \
        --health-interval=2s \
        --health-timeout=5s \
        --health-retries=20 \
        --health-start-period=10s \
        docker.io/library/alpine:3.22 \
        sleep infinity
    '';
  };

  # Same guard as the Webapp door: a `podman rm` or a failed cleanup must not
  # leave the group empty (Sablier would answer the JSON 404 "group
  # hermes-mobile not found" instead of the waiting page).
  systemd.services.hermes-mobile-door-ensure = {
    description = "Recreate the Hermes Mobile Sablier door if it disappeared";
    after = ["podman.socket"];
    path = [pkgs.podman];
    serviceConfig.Type = "oneshot";
    script = ''
      # `systemctl start` is a no-op on a oneshot unit that is already
      # "active (exited)"; only a restart re-runs the create script.
      podman container exists hermes-mobile-door || systemctl restart hermes-mobile-door.service
    '';
  };

  systemd.timers.hermes-mobile-door-ensure = {
    description = "Guard the existence of the Hermes Mobile Sablier door";
    wantedBy = ["timers.target"];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "2min";
    };
  };

  # Watcher: podman events of the door -> start/stop of the agent server. Root,
  # like sablier itself (rootful podman). health_status and exec events fall
  # into the catch-all: they must never drive the server.
  systemd.services.hermes-mobile-door-watch = {
    description = "Follow the Sablier door of Hermes Mobile: start/stop the agent server";
    wantedBy = ["multi-user.target"];
    wants = ["podman.socket" "hermes-mobile-door.service"];
    after = ["podman.socket" "network-online.target" "hermes-mobile-door.service"];
    path = [pkgs.podman pkgs.systemd pkgs.coreutils];
    serviceConfig = {
      ExecStart = "${pkgs.writeShellScript "hermes-mobile-door-watch" ''
        set -u
        sync() {
          if [ "$(podman inspect -f '{{.State.Running}}' hermes-mobile-door 2>/dev/null)" = "true" ]; then
            systemctl start hermes-mobile-serve.service || true
          else
            systemctl stop hermes-mobile-serve.service || true
          fi
        }
        sync
        while :; do
          # A 20 s slice of the event stream, then a full re-sync: an activation
          # that started the server unit directly (older generation) or an event
          # lost while podman restarted is corrected within one slice.
          timeout 20 podman events --filter container=hermes-mobile-door --format '{{.Status}}' 2>/dev/null |
          while read -r action; do
            case "$action" in
              start) systemctl start hermes-mobile-serve.service || true ;;
              stop|die|remove) systemctl stop hermes-mobile-serve.service || true ;;
              *) : ;;
            esac
          done
          sync
          sleep 2
        done
      ''}";
      Restart = "always";
      RestartSec = 5;
    };
  };

  # Voice settings: same user as the backend, state in the Hermes home.
  systemd.services.hermes-voice-settings = {
    description = "Hermes vocal: voice settings and preview synthesis";
    wantedBy = ["multi-user.target"];
    after = ["network.target"];
    serviceConfig = {
      User = config.services.hermes-agent.user;
      Group = config.services.hermes-agent.group;
      WorkingDirectory = "/var/lib/hermes/workspace";
      Environment = [
        "HOME=/var/lib/hermes"
        "VOICE_SETTINGS_PORT=${toString voiceSettingsPort}"
        "VOICE_SETTINGS_STATE=${voiceSettingsState}"
      ];
      ExecStart = "${voiceSettingsPython} ${voiceSettingsScript}";
      Restart = "always";
      RestartSec = 5;
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = false;
      ReadWritePaths = ["/var/lib/hermes/.hermes"];
    };
  };

  # Local proxy: the only loopback entry point; it rewrites the Host the
  # server imposes, lets the WebSocket Upgrade through, and announces to the backend
  # https + the real client IP (Secure cookies, audit) via X-Forwarded-*.
  services.nginx.virtualHosts."hermes-mobile-proxy" = {
    listen = [
      {
        addr = "127.0.0.1";
        port = proxyPort;
      }
    ];
    locations."/" = {
      proxyPass = backendUrl;
      proxyWebsockets = true;
      extraConfig = ''
        proxy_set_header Host ${backendHost};
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
      '';
    };

    # Web voice client (same-origin: auth gate cookies + /api/ws).
    # The page itself contains no secret: the connection is made via the
    # form, then all /api/* requests go back through the proxy above.
    locations."= /voice" = {
      alias = "${voicePage}/voice.html";
      extraConfig = "default_type text/html; add_header Cache-Control \"no-store\";";
    };
    locations."= /voice/" = {
      return = "302 /voice";
    };

    # Voice settings API (state, catalog, previews, synthesis). A prefix
    # more specific than "/": it wins over the backend proxy.
    locations."/voice/api/" = {
      proxyPass = "http://127.0.0.1:${toString voiceSettingsPort}/";
      extraConfig = ''
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_read_timeout 120s;
        proxy_send_timeout 120s;
        client_max_body_size 1m;
        proxy_buffering off;
      '';
    };

  };

  # Pangolin public resource, applied by the site that carries the blueprint
  # (so tower): `site` is omitted on purpose, cf. services/newt.
  # The resource name "hermes-pocket" is kept on purpose: it is
  # the existing identity on the Pangolin side for this domain, renaming it would
  # create a second resource on an already taken domain. Only the backend
  # behind it changed (default profile).
  # No `auth` block: it is the only way to let the native app
  # connect (browser SSO impossible), exactly like the jellyfin
  # resource. The target stays loopback, only nginx is published.
  services.newt.blueprint.proxy-resources.hermes-pocket = {
    name = "hermes-pocket";
    protocol = "http";
    full-domain = "hermes-mobile.marcpartensky.com";
    targets = [
      {
        hostname = "127.0.0.1";
        # The Sablier front of the intra Traefik (services/sablier.front.port),
        # NOT the mobile proxy: Traefik serves the waiting page while the door
        # is closed, starts the door container, then forwards to 9129.
        port = config.services.sablier.front.port;
        method = "http";
        healthcheck = {
          enabled = true;
          hostname = "127.0.0.1";
          port = config.services.sablier.front.port;
          # Traefik's /ping on the front, answered outside every router: the
          # probe does NOT wake the door. Must stay enabled, otherwise a target
          # left "unhealthy" is dropped from the server list ("no available
          # server").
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

  # Canonical name for the same backend (02/12/2026). `hermes-mobile-serve`
  # stopped being the mobile app's private backend: it is now the machine-level
  # server every human client attaches to (phone, macOS Desktop as a remote
  # gateway, browser). `hermes-pocket` stays published until marc has moved his
  # clients over, so the rename costs no downtime; then it can go.
  services.newt.blueprint.proxy-resources.hermes-agent = {
    name = "hermes-agent";
    protocol = "http";
    full-domain = "ai.marcpartensky.com";
    targets = [
      {
        hostname = "127.0.0.1";
        # Same Sablier front as hermes-mobile: ai.marcpartensky.com serves the
        # same agent server, so it must go through the same door.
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

  # Sablier front: the tailnet names (`hermes-mobile`, `hermes-mobile.intra...`)
  # and the public name end on the intra proxy, which wakes the door before
  # forwarding. `group` is the sablier.group of the door container.
  services.sablier.frontedServices.hermes-mobile = {
    group = "hermes-mobile";
    displayName = "Hermes Mobile";
    # The agent server is the expensive one (a loaded `hermes serve` held
    # 25-30 % of a core all day). A native client never reads the waiting page,
    # so a longer session means fewer cold starts for the phone and the Desktop.
    sessionDuration = "2h";
    publicHost = "hermes-mobile.marcpartensky.com";
  };

  # ai.marcpartensky.com is the SAME backend (canonical name of the resource
  # above). It has no router of its own in the Sablier module (one publicHost
  # per fronted service), so it gets the same middleware on the same front:
  # without it, ai.* would either bypass the door (direct 9129) or answer 502
  # while the server is down.
  services.traefik.dynamicConfigOptions.http.routers."hermes-mobile-ai-pangolin" = {
    rule = "Host(`ai.marcpartensky.com`)";
    entryPoints = [ "web" ];
    service = "hermes-mobile";
    middlewares = [ "sablier-hermes-mobile" ];
  };

  assertions = [
    {
      assertion = !(lib.elem backendPort config.networking.firewall.allowedTCPPorts);
      message = "hermes-mobile: port ${toString backendPort} (full agent API, protected by an auth gate) must not be opened on the firewall.";
    }
    {
      assertion = !(lib.elem proxyPort config.networking.firewall.allowedTCPPorts);
      message = "hermes-mobile: port ${toString proxyPort} (backend proxy) must not be opened on the firewall.";
    }
  ];
}
