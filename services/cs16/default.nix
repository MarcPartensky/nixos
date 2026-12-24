# Counter-Strike 1.6 dedicated server (HLDS, SteamCMD app 90) on tower,
# started and stopped on demand.
#
# Sablier only wakes on HTTP, and a CS 1.6 client speaks UDP 27015, so the
# door cannot be the game server itself. The shape here:
#
#   https://cs16 (tailnet) / cs16.marcpartensky.com
#     -> Traefik -> middleware sablier-sd-cs16 (Sablier systemd provider)
#     -> door unit cs16-sablier.service starts cs16.service
#     -> cs16.service serves the control page on 127.0.0.1:9199
#     -> "Demarrer" boots HLDS (steam-run -> hlds_run, app 90 / cstrike)
#     -> the game listens on UDP 27015 and the client joins it DIRECTLY
#        (connect <tailnet IP of tower>:27015), never through the proxies.
#
# Zero at boot: cs16.service has wantedBy = [] and the door stays inactive
# until Sablier starts it. The HLDS process itself is a child of the control
# page (steam-run/bubblewrap inside it), and the page stops it after
# EMPTY_STOP_SECONDS with zero players (A2S poll), so an idle server costs
# nothing even while the page is open. The Sablier session (30m) only gates
# the page: nobody loading it for 30 min stops HLDS even mid-game, which is
# why the empty-player timer is the real stop condition and the door session
# is generous.
#
# The public Pangolin door is deliberately NOT declared here: a native game
# client cannot do an SSO dance, and Pangolin's UDP mode would need the
# proxy port reserved on the VPS. cs16.marcpartensky.com therefore only ever
# leads to this page (sso-enabled = true in the blueprint below); the game
# itself is reachable on the tailnet.
{ config, pkgs, ... }:
let
  domain = "cs16.marcpartensky.com";
  httpPort = 9199;
  gamePort = 27015;

  app = pkgs.writeShellScriptBin "cs16" ''
    exec ${pkgs.python3}/bin/python3 ${./server.py}
  '';

  # Same reason as homepage-sablier / kasmvnc-sablier: Sablier reads the
  # [X-Sablier] section from the unit FILE, which unitConfig cannot write.
  doorStart = pkgs.writeShellScript "cs16-sablier-start" ''
    set -eu
    ${pkgs.systemd}/bin/systemctl reset-failed cs16.service >/dev/null 2>&1 || true
    ${pkgs.systemd}/bin/systemctl start cs16.service
    for _ in $(${pkgs.coreutils}/bin/seq 1 60); do
      if ${pkgs.curl}/bin/curl -sf -o /dev/null --max-time 2 http://127.0.0.1:${toString httpPort}/healthz; then
        exit 0
      fi
      ${pkgs.coreutils}/bin/sleep 1
    done
    echo "cs16: control page did not answer within 60s" >&2
    exit 1
  '';

  doorStop = pkgs.writeShellScript "cs16-sablier-stop" ''
    set -eu
    ${pkgs.systemd}/bin/systemctl stop cs16.service
  '';
in
{
  users.users.cs16 = {
    isSystemUser = true;
    group = "cs16";
    home = "/var/lib/cs16";
    description = "Counter-Strike 1.6 server (HLDS)";
  };
  users.groups.cs16 = { };

  systemd.services.cs16 = {
    description = "CS 1.6 control page and HLDS launcher";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    # Zero at boot: the Sablier door starts this unit on first request.
    wantedBy = [ ];
    environment = {
      CS16_STATE = "/var/lib/cs16";
      CS16_STEAM_RUN = "${pkgs.steam-run}/bin/steam-run";
      CS16_HTTP_PORT = toString httpPort;
      CS16_GAME_PORT = toString gamePort;
      CS16_MAXPLAYERS = "16";
      CS16_HOSTNAME = "tower cs16";
      CS16_EMPTY_STOP_SECONDS = "600";
      # Nothing in the unit may resolve intl domains through the LAN DNS:
      # SteamCMD downloads from steamcdn-a.akamaihd.net by name.
      HOME = "/var/lib/cs16";
    };
    serviceConfig = {
      ExecStart = "${app}/bin/cs16";
      User = "cs16";
      Group = "cs16";
      StateDirectory = "cs16";
      Restart = "on-failure";
      RestartSec = 5;
      # bubblewrap needs user namespaces; the unit stays unprivileged.
      PrivateUsers = false;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      ReadWritePaths = [ "/var/lib/cs16" ];
      # HLDS binds UDP 0.0.0.0:27015 itself; the control page is loopback
      # only, and the firewall (tower profile) gates who may join.
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
    };
  };

  systemd.units."cs16-sablier.service" = {
    text = ''
      [Unit]
      Description=Sablier door: start the CS 1.6 control page on first request, stop it when idle

      [X-Sablier]
      Enable=true
      Group=cs16

      [Service]
      Type=oneshot
      RemainAfterExit=yes
      TimeoutStartSec=120
      TimeoutStopSec=60
      ExecStart=${doorStart}
      ExecStop=${doorStop}
    '';
    enable = true;
  };

  # `cs16` is the modules/intra-hosts.nix name (-> 127.0.0.1:9199). The
  # middleware attaches to https://cs16 and cs16.intra.*, and publicHost adds
  # the loopback router newt targets on the Sablier front (9080).
  services.sablier.systemdFrontedServices.cs16 = {
    group = "cs16";
    unit = "cs16-sablier.service";
    displayName = "Counter-Strike 1.6 (tower)";
    publicHost = domain;
    # The door only gates the control PAGE (HLDS stops itself when empty),
    # so a long session costs nothing and a short one cannot kill a game
    # in progress because nobody reloaded the page.
    sessionDuration = "30m";
  };

  # Public door to the page only. SSO on purpose: the page can start and
  # stop a server, so it is an admin surface, not a public page.
  services.newt.blueprint.proxy-resources.cs16 = {
    name = "cs16";
    protocol = "http";
    full-domain = domain;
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

  # Game traffic: UDP 27015, reachable from the trusted interfaces only
  # (tailscale0, ygg). The control page stays loopback behind the proxy.
  networking.firewall.trustedInterfaces = [ "tailscale0" ];
  networking.firewall.allowedUDPPorts = [ gamePort ];
}
