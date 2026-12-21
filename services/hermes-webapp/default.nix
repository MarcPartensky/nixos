# services/hermes-webapp/default.nix
# Hermes Webapp: the front of the DESKTOP app served in a browser.
#
# This is not the dashboard (services/hermes-dashboard, dash.marcpartensky.com)
# nor the third-party WebUI (services/hermes-webui): it is the desktop's React renderer,
# served by the default profile's GATEWAY on its own listener
# (`gateway/webapp_listener.py`, `webapp:` in config.yaml). A single
# conversation, shared with the CLI, the native desktop and Matrix, since it is
# the same gateway process serving everyone.
#
# Chain: Pangolin (hermes.marcpartensky.com, `hermes-webui` resource of the
#          newt blueprint, target retargeted to this proxy)
#          -> 127.0.0.1:9124 (nginx)
#          -> 127.0.0.1:9123 (gateway Webapp listener, default profile)
#
# Host and Origin are rewritten to the declared public hostname here, and for a
# reason (measured 09/12/2026): the listener accepts only the Host that
# `webapp.public_url` declares (`web_server_boundary._is_accepted_host` = bound
# host or that one public hostname) and validates the WebSocket `Origin` against
# the same set. tower also serves this app on the mesh, as `https://hermes` and
# `https://hermes.intra.marcpartensky.com` (modules/intra-hosts.nix), and those
# doors answered
#   {"detail":"Invalid Host header. Dashboard requests must use the bound hostname
#    or the configured public hostname."}
# so the capi tile, which prefers the mesh door, landed on a JSON error instead of
# the app. Rewriting the Host to the public name - not to `127.0.0.1:9123`, which
# would make the WS guard reject the Origin - accepts every door; the Origin is
# rewritten ONLY from those two of our own mesh origins, any other origin passes
# through unchanged and is still refused. This proxy listens on loopback only, so
# nothing is trusted here that was not already trusted.
#
# Auth: `public_url` ENGAGES the dashboard login gate even on a loopback
# bind (`listener_auth_required` + `public_hosts_engage_gate`). The provider
# is the simple password (plugins/dashboard_auth/basic), fed by the
# sops file `hermes_webapp_gate_env` (identifier, password, session
# signing key). No secret value enters the nix store.
#
# Isolation: the Webapp serves ONE profile, so ONE agent. Anyone who passes
# the gate sees ALL the sessions of that profile (no partitioning per
# account). Hence a single-user gate as long as there is only one profile; one
# user per person = one profile + one standalone gateway per person.
{
  config,
  lib,
  pkgs,
  ...
}: let
  webappPort = 9123;
  proxyPort = 9124;
  webappHost = "127.0.0.1:${toString webappPort}";
  publicUrl = "https://hermes.marcpartensky.com";
in {
  # The gateway re-reads `webapp` at startup: a switch only sets the
  # config (restartIfChanged = false on the unit side), the listener appears at the
  # next gateway restart.
  services.hermes-agent.settings.webapp = {
    enabled = true;
    host = "127.0.0.1";
    port = webappPort;
    public_url = publicUrl;
  };

  # Gate: identifier + password (hashed in memory at startup) + signing
  # key. dotenv content, concatenated into $HERMES_HOME/.env at activation.
  sops.secrets."hermes_webapp_gate_env" = lib.mkIf config.services.hermes.enableAgent {
    key = "hermes_webapp_gate_env";
    sopsFile = ../../secrets/hermes-webapp.yml;
    owner = config.services.hermes-agent.user;
    group = config.services.hermes-agent.group;
    mode = "0400";
  };

  services.hermes-agent.environmentFiles = lib.mkIf config.services.hermes.enableAgent [
    config.sops.secrets."hermes_webapp_gate_env".path
  ];

  # The listener accepts exactly one hostname (its `webapp.public_url`) and
  # checks the WebSocket Origin against the same set, so every door of this app -
  # public domain, `hermes.intra.marcpartensky.com`, short `hermes` - is made to
  # look like the public one here. The map rewrites an Origin only when it is one
  # of our two mesh doors; anything else is passed through untouched and the WS
  # guard refuses it as before.
  # The gate answers an unauthenticated page load with `302 /login?next=...`,
  # and `/login` is the provider CHOOSER: a password form plus a "Sign in with
  # Self-Hosted OIDC" button. That screen is what marc does not want on the way
  # in (13/12/2026): every door - the capi tile, a bookmark, a fresh browser -
  # should start the OIDC round trip directly, and the Zitadel session already
  # in the browser makes it silent.
  #
  # The gateway has that behaviour (`dashboard_auth/middleware._auto_sso_response`)
  # but only when a SINGLE interactive provider is registered, and the password
  # provider stays on purpose (marc's fallback door), so the hop is made here.
  #
  # Only the gate's own bounce is rewritten, never a bare `/login`: the SPA's
  # "Signed out" link and a hand-typed URL must land on the chooser, or signing
  # out would sign the browser straight back in (the IdP session is still
  # there). A `next=` is the marker of the gate's bounce, and the `chooser=1`
  # query keeps a reachable way to the password form from anywhere.
  services.nginx.appendHttpConfig = ''
    map $http_origin $hermes_webapp_origin {
      default                                  $http_origin;
      "https://hermes"                         "https://hermes.marcpartensky.com";
      "https://hermes.intra.marcpartensky.com" "https://hermes.marcpartensky.com";
    }

    # `/login?next=...` (the gate's bounce) -> start the OIDC sign-in.
    map "$uri$args" $hermes_webapp_login_auto {
      default        0;
      ~^/loginnext=  1;
    }
    # `next` is carried over as the RAW query string, so the encoded deep link
    # the gate built survives untouched.
    map $args $hermes_webapp_login_query {
      ""      "";
      default "&$args";
    }
  '';

  services.nginx.virtualHosts."hermes-webapp-proxy" = {
    listen = [
      {
        addr = "127.0.0.1";
        port = proxyPort;
      }
    ];
    # An ALIAS door (`hermes`, `hermes.intra.marcpartensky.com`) must not START an
    # OIDC sign-in: the PKCE cookie is host-scoped to the name the browser used,
    # while the IDP always returns to the `webapp.public_url` callback, so the
    # gateway answers 400 "Missing PKCE state cookie" (measured 12/12/2026 on the
    # desktop's native flow: start on the intra door, callback on the public one).
    # Upstream fixed this gateway-side (commit 1ff7b19489, "a sign-in started on
    # another host completes on the configured public URL"), but the pinned
    # hermes-agent rev predates it, so the proxy performs the same one-hop move
    # for the two routes that plant that cookie. Everything else (API, WebSocket,
    # assets) is served in place, so a desktop can keep the intra door as its
    # gateway URL and the browser only leaves it for the sign-in round trip.
    # Drop this block when the hermes-agent input reaches that commit.
    extraConfig = ''
      if ($host != hermes.marcpartensky.com) {
        rewrite ^/auth/(login|native/authorize)$ https://hermes.marcpartensky.com$request_uri? redirect;
      }

      # Unauthenticated page load: skip the chooser and start the OIDC provider
      # directly (the trigger and its two exceptions are documented with the
      # maps in `appendHttpConfig`). The URL is absolute on purpose: a relative
      # `return` is absolutized by nginx with the listener's port
      # (`http://host:9124/...`), and the sign-in must happen on the public
      # hostname the Zitadel redirect_uri is registered for.
      if ($hermes_webapp_login_auto) {
        return 302 https://hermes.marcpartensky.com/auth/login?provider=self-hosted$hermes_webapp_login_query;
      }
    '';
    locations."/" = {
      proxyPass = "http://${webappHost}";
      proxyWebsockets = true;
      extraConfig = ''
        proxy_set_header Host ${lib.removePrefix "https://" publicUrl};
        proxy_set_header Origin $hermes_webapp_origin;
        proxy_set_header X-Forwarded-Host $host;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
      '';
    };
  };

  # ---- Sablier: the public door only exists on demand ----------------------
  # Sablier (services/sablier) drives CONTAINERS, and this Webapp is not one: it
  # is the `webapp` listener INSIDE hermes-agent.service, the same process as
  # the desktop, the CLI and Matrix, which must never stop. So the container
  # Sablier starts and stops here is the DOOR, not the app: an empty
  # `sleep infinity` container whose only meaningful state is "door open"
  # (label sablier.group). The Traefik middleware `sablier-hermes-webapp`
  # turns a closed door into the Sablier waiting page, starts the container,
  # then the request is forwarded to 127.0.0.1:9124 as usual.
  #
  # Consequence, stated honestly: this saves no RAM (the gateway runs anyway).
  # What is gained is that the public URL answers the Sablier waiting page
  # instead of the app unless it was asked for less than `sessionDuration` ago.
  services.sablier = {
    enable = true;
    # 30 min without a single request closes the door again. An open WebSocket
    # (a tab on the app) counts as traffic: the door stays open while a
    # conversation is live.
    sessionDuration = "30m";
  };

  # A container Sablier can start and stop must PERSIST while it is stopped. The
  # oci-containers module runs `podman run --rm`, so a Sablier stop destroys the
  # container, the group becomes empty and the front answers the JSON error
  # "group hermes-webapp not found" instead of the waiting page (measured
  # 05/12/2026). Hence a plain, idempotent `podman create` at boot and at every
  # switch: systemd only guarantees the container EXISTS, Sablier owns its
  # start/stop lifecycle from there. Nothing runs until the first request.
  systemd.services.hermes-door = {
    description = "Sablier door container of the Hermes Webapp (created, never run by systemd)";
    wantedBy = ["multi-user.target"];
    wants = ["network-online.target"];
    after = ["network-online.target" "podman.service"];
    path = [pkgs.podman];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -eu
      podman pull --quiet docker.io/library/alpine:3.22 ||
        echo "hermes-door: image pull failed, keeping the local copy"
      podman rm --force hermes-door >/dev/null 2>&1 || true
      podman create \
        --name hermes-door \
        --log-driver=journald \
        --health-cmd=true \
        --health-interval=10s \
        --label sablier.enable=true \
        --label sablier.group=hermes-webapp \
        docker.io/library/alpine:3.22 \
        sleep infinity
    '';
  };

  # Sablier discovers the groups ONCE, at startup, from the containers that are
  # RUNNING (plus the podman events it sees afterwards). A door that is merely
  # Created is invisible at that moment, the group never materialises and the
  # front answers the JSON "group hermes-webapp not found" (measured
  # 05/12/2026). So start the door right before Sablier's scan; Sablier's own
  # autostop closes it immediately after, which leaves the door shut.
  systemd.services.sablier.serviceConfig.ExecStartPre = [
    "+${pkgs.writeShellScript "sablier-door-priming" ''
      set -eu
      ${pkgs.podman}/bin/podman start hermes-door >/dev/null 2>&1 || true
    ''}"
  ];

  # Sablier scans the containers once at startup: when it starts before the door
  # exists it never learns the group ("group not found", available_groups does
  # not list hermes-webapp) until the next restart, measured 05/12/2026 on the
  # very switch that created the container. Hence the ordering below.
  systemd.services.sablier.after = ["hermes-door.service"];
  systemd.services.sablier.wants = ["hermes-door.service"];

  # A `podman rm`, a `podman prune`, or a failed cleanup can remove the door
  # while its oneshot unit still reports "active (exited)": systemd then never
  # recreates it and Sablier answers the JSON 404 "group hermes-webapp not
  # found" instead of the waiting page (measured 05/12/2026). This guard puts
  # the container back within two minutes.
  systemd.services.hermes-door-ensure = {
    description = "Recreate the Hermes Webapp Sablier door if it disappeared";
    after = ["podman.socket"];
    path = [pkgs.podman];
    serviceConfig.Type = "oneshot";
    script = ''
      # `systemctl start` is a no-op on a oneshot unit that is already
      # "active (exited)"; only a restart re-runs the create script.
      podman container exists hermes-door || systemctl restart hermes-door.service
    '';
  };

  systemd.timers.hermes-door-ensure = {
    description = "Guard the existence of the Hermes Webapp Sablier door";
    wantedBy = ["timers.target"];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "2min";
    };
  };

  # `hermes` is the modules/intra-hosts.nix name of this Webapp (-> 9124): the
  # generated router `hermes-pangolin` forwards to it, and the middleware also
  # guards the tailnet names (`https://hermes`), so both paths wake the door.
  services.sablier.frontedServices.hermes = {
    group = "hermes-webapp";
    displayName = "Hermes";
    publicHost = "hermes.marcpartensky.com";
    # Hermes Desktop and the phone attach to `hermes.intra...` as native clients:
    # a waiting page there is a broken backend for them, not a page to reload.
    # The public host keeps its door; the agent is up anyway (Matrix, cron).
    wakeIntra = false;
  };

  # Safeguard: never a port at the firewall (the Webapp gives a full shell).
  assertions = [
    {
      assertion = !(lib.elem webappPort config.networking.firewall.allowedTCPPorts);
      message = "hermes-webapp: port ${toString webappPort} (desktop front, tools and terminal) must not be opened at the firewall.";
    }
    {
      assertion = !(lib.elem proxyPort config.networking.firewall.allowedTCPPorts);
      message = "hermes-webapp: port ${toString proxyPort} (Webapp listener proxy) must not be opened at the firewall.";
    }
  ];
}
