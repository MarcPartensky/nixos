# services/hermes-mobile/default.nix
# The machine-level Hermes server of tower: ONE `hermes serve` (no --isolated)
# on the DEFAULT profile, reached by every human client — the "Hermes Mobile"
# app (F-Droid, com.m57.hermescontrol) through Pangolin, and the macOS Desktop
# attached as a remote gateway (Settings -> Gateways -> https://ai.marcpartensky.com,
# sign-in once with the password of hermes_mobile_env). Same agent as the Matrix
# gateway (hermes-agent) and the dashboard (hermes-dashboard): same history,
# memory, skills, model.
#
# Chain (tailnet, the path the phone actually uses since 08/12/2026):
#   https://hermes-mobile.intra.marcpartensky.com (public LE wildcard, trusted
#          by Android) -> traefik-intra 9443 -> 127.0.0.1:9129 (nginx, rewrites
#          Host: 127.0.0.1:9119) -> 127.0.0.1:9119 (hermes serve).
# Public names (hermes-mobile / ai.marcpartensky.com) stay as a second door:
#          Pangolin (SSO DISABLED, the server has its own password gate)
#          -> newt (site tower) -> 9129, same nginx.
#
# No Sablier in this chain (removed 08/12/2026): the door answered its "Starting
# Hermes Mobile..." waiting page to the native app, which cannot read it, and the
# whole scheme depended on the server being started by a podman event. The
# server is now wantedBy multi-user: one cold start, none after.
#
# Several serves on the same state.db are still normal (gateway, dashboard), but
# there is exactly ONE machine-level serve: Hermes Desktop used to spawn one
# `serve --isolated` per saved SSH connection (5 of them on 05-07/12/2026), which
# is what hermes-serve-guard below now prevents.
#
# Native auth gate ACTIVE: the sops secret hermes_mobile_env (key of
# secrets/hermes-mobile.yml, dotenv) declares
# HERMES_DASHBOARD_PUBLIC_URL=https://hermes-mobile.marcpartensky.com +
# HERMES_DASHBOARD_BASIC_AUTH_*; a non-loopback public_url engages
# auth_required=true even on a loopback bind (upstream doctrine). Without this
# gate, the headless server would serve the root page with
# window.__HERMES_SESSION_TOKEN__ in clear behind a Pangolin resource without
# SSO: session token leak (incident of 19/10/2026, cf. pocket history).
# Until 07/12/2026 those values sat in the PLAINTEXT file
# /var/lib/hermes/.hermes/mobile-serve.env.
#
# Client flow ("Hermes Mobile" F-Droid app, Username & Password mode):
# POST /auth/password-login (basic provider, credentials in hermes_mobile_env)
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

  # The upstream module builds its OWN units on an overridden package
  # (nix/moduleCommon.nix: effectivePackage = package.override with
  # services.hermes-agent.extraPythonPackages/extraDependencyGroups); that wrapper
  # prepends each extra's site-packages to PYTHONPATH. The units defined in THIS
  # file launched ${config.services.hermes-agent.package}/bin/hermes, the RAW
  # package, so they silently ran without any Hermes-local Python patch of
  # services/hermes/default.nix: no psycopg2, no managed-home fix, no MCP cache
  # hook, and no prompt.history.* backport (the phone got "-32601 unknown method:
  # prompt.history.add" and showed it as a chat error, 14/12/2026). Same override
  # as the module, so those patches now reach this backend too.
  hermesPackage = config.services.hermes-agent.package.override (prev: {
    extraPythonPackages =
      (prev.extraPythonPackages or [ ]) ++ config.services.hermes-agent.extraPythonPackages;
    extraDependencyGroups =
      (prev.extraDependencyGroups or [ ]) ++ config.services.hermes-agent.extraDependencyGroups;
  });

  # Default profile: /var/lib/hermes/.hermes (Nix-managed config, .managed
  # marker written by the NixOS activation, so config writes from the
  # app are refused as from the dashboard).
  profileDir = "/var/lib/hermes/.hermes";
  backendPort = 9119;
  proxyPort = 9129;
  backendUrl = "http://127.0.0.1:${toString backendPort}";
  backendHost = "127.0.0.1:${toString backendPort}";
in {
  # Auth gate of the mobile backend: dotenv (HERMES_DASHBOARD_PUBLIC_URL,
  # BASIC_AUTH_USERNAME/PASSWORD/SECRET, SESSION_TOKEN) read as an
  # EnvironmentFile by the unit below. It used to be the PLAINTEXT file
  # /var/lib/hermes/.hermes/mobile-serve.env, written by hand and readable by
  # the agent; the value now lives in secrets/hermes-mobile.yml (tower only)
  # and sops-nix materialises it in /run/secrets, root 0400, which systemd reads
  # as root before dropping to the service user. Rotation = `sops set
  # secrets/hermes-mobile.yml hermes_mobile_env` then a switch (the unit has
  # restartIfChanged=false, so it picks the new values at its next start).
  sops.secrets."hermes_mobile_env" = {
    key = "hermes_mobile_env";
    sopsFile = ../../secrets/hermes-mobile.yml;
  };

  systemd.services.hermes-mobile-serve = {
    # A NixOS rebuild must not cut this server: the mobile sessions
    # live inside it. The new config applies at the next startup.
    restartIfChanged = false;
    description = "Hermes serve (default profile): backend of the Hermes Mobile app";
    # Always on: a native client cannot read a Sablier waiting page, so the
    # on-demand door only produced cold-start failures on the phone.
    wantedBy = ["multi-user.target"];
    wants = ["network-online.target"];
    after = ["network-online.target"];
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
        # First on PYTHONPATH so `site` imports our sitecustomize: the interpreter
        # hooks (MCP schema cache, prompt.history backport) live there. The package
        # wrapper appends its own entries, so this value stays ahead of them.
        "PYTHONPATH=${config.services.hermes.hooksSitePackages}"
      ];

      # .env = provider keys of the default profile; the second entry is the sops
      # secret holding the auth-gate dotenv (public_url, basic auth), rendered
      # by sops-nix in /run/secrets. Both off the nix store.
      EnvironmentFile = [
        "${profileDir}/.env"
        config.sops.secrets."hermes_mobile_env".path
      ];

      # Single backend for the HUMANS (02/12/2026): without --isolated this is
      # the machine-level server. But hermes-backend (dashboard, 9120) is also
      # always on and grabs the host-owner slot first at boot, which made this
      # unit exit 78 in a loop for hours (08/12/2026: 3260 restarts, the app saw
      # the Sablier page instead of the backend). --isolated is what lets the
      # two coexist on the same host and the same state.db: a dedicated server
      # scoped to the default profile, not a second host owner.
      ExecStart = "${hermesPackage}/bin/hermes serve --port ${toString backendPort} --host 127.0.0.1 --isolated";

      Restart = "on-failure";
      RestartSec = 5;
    };
  };

  # ---- Sablier door: REMOVED 08/12/2026 -------------------------------
  # The door container (alpine sleep infinity), its ensure timer and the podman
  # event watcher are gone with the on-demand scheme (cf. the header). The
  # leftover container is stopped by sablier's auto-stop-on-startup and can be
  # removed by hand with `podman rm hermes-mobile-door`.


  # Single-serve guard: keep the pile-up of Desktop backends from coming back.
  # Hermes Desktop opens one `serve --isolated --ssh-owner-nonce` per saved SSH
  # connection and respawns it within seconds when it dies, so a blind kill only
  # produces churn. serve-guard.py therefore never touches a backend a window can
  # still own (lease in runtime/active_sessions.json, logind session active): it
  # only reaps the ones whose SSH session is closing/dead for 15+ minutes, and
  # warns (journal + `hermes send`) as soon as more than one is alive.
  systemd.services.hermes-serve-guard = {
    description = "Reap abandoned Hermes Desktop backends (single-serve invariant)";
    after = ["network.target"];
    path = [config.services.hermes-agent.package pkgs.python3];
    serviceConfig = {
      Type = "oneshot";
      User = config.services.hermes-agent.user;
      Group = config.services.hermes-agent.group;
      Slice = "hermes.slice";
      ExecStart = "${pkgs.python3}/bin/python3 ${./serve-guard.py}";
    };
  };

  systemd.timers.hermes-serve-guard = {
    description = "Check the single-serve invariant on Hermes backends";
    wantedBy = ["timers.target"];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "5min";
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
        # Direct to the mobile nginx (no Sablier door in front any more).
        port = proxyPort;
        method = "http";
        healthcheck = {
          enabled = true;
          hostname = "127.0.0.1";
          port = proxyPort;
          # /api/status answers without a session (it is the only anonymous
          # route), so the probe stays cheap and does not need the gate.
          path = "/api/status";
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
        # Same nginx as hermes-mobile: ai.marcpartensky.com serves the same
        # agent server.
        port = proxyPort;
        method = "http";
        healthcheck = {
          enabled = true;
          hostname = "127.0.0.1";
          port = proxyPort;
          path = "/api/status";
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

  # Tailnet names: `hermes-mobile` and `hermes-mobile.intra.marcpartensky.com`
  # come from modules/intra-hosts.nix and point straight at the mobile nginx
  # (9129). No Sablier middleware is attached to them any more (there is no
  # frontedServices entry for this service), which is precisely what makes the
  # phone's first request work instead of landing on a waiting page.
  #
  # ai.marcpartensky.com is the same backend. Its loopback router still exists
  # for newt (which publishes the public resource on 127.0.0.1), but it carries
  # no Sablier middleware any more.
  services.traefik.dynamicConfigOptions.http.routers."hermes-mobile-ai-pangolin" = {
    rule = "Host(`ai.marcpartensky.com`)";
    entryPoints = [ "web" ];
    service = "hermes-mobile";
    middlewares = [ ];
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
