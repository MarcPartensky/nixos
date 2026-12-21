# Homepage (gethomepage.dev): Next.js, widgets, YAML config in the flake.
{
  lib,
  pkgs,
  ...
}: let
  domain = "homepage.marcpartensky.com";
  appPort = 8612;
  port = 8672;

  # Sablier door (see the block at the end of the file). Commands are named
  # scripts because the door unit is raw text: Sablier reads the [X-Sablier]
  # section of the unit FILE, which systemd.services/unitConfig cannot write.
  doorStart = pkgs.writeShellScript "homepage-sablier-start" ''
    set -eu
    # reset-failed first: a unit left "failed" (bad YAML, port clash) refuses a
    # plain start, and Sablier would answer the error page forever.
    ${pkgs.systemd}/bin/systemctl reset-failed homepage-dashboard.service >/dev/null 2>&1 || true
    ${pkgs.systemd}/bin/systemctl start homepage-dashboard.service
    # Sablier holds the visitor on its waiting page while ExecStart runs, so the
    # door only reports ready once the app really answers: otherwise the first
    # request after the wake lands on a 502.
    for _ in $(${pkgs.coreutils}/bin/seq 1 60); do
      if ${pkgs.curl}/bin/curl -sf -o /dev/null --max-time 2 http://127.0.0.1:${toString appPort}/; then
        exit 0
      fi
      ${pkgs.coreutils}/bin/sleep 1
    done
    echo "homepage: port ${toString appPort} did not answer within 60s" >&2
    exit 1
  '';

  doorStop = pkgs.writeShellScript "homepage-sablier-stop" ''
    set -eu
    # Homepage holds no session and runs no job: stopping the unit IS the
    # scale-to-zero (124 MB of RSS back). The dashboard is rebuilt from the
    # store config on the next wake, nothing is lost.
    ${pkgs.systemd}/bin/systemctl stop homepage-dashboard.service
  '';
in {
  services.homepage-dashboard = {
    enable = true;
    listenPort = appPort;
    allowedHosts = "*";
    settings = {
      title = "Homelab";
      description = "tower, self-hosted services";
      theme = "dark";
      color = "slate";
      statusStyle = "dot";
      hideVersion = true;
      layout = {
        "Media" = { style = "row"; columns = 4; };
        "Files" = { style = "row"; columns = 4; };
        "Agent" = { style = "row"; columns = 4; };
        "Apps" = { style = "row"; columns = 4; };
        "Development" = { style = "row"; columns = 4; };
        "Remote desktops" = { style = "row"; columns = 4; };
        "System" = { style = "row"; columns = 4; };
      };
    };
    widgets = [
      {
        search = {
          provider = "duckduckgo";
          target = "_blank";
        };
      }
      {
        glances = {
          url = "http://127.0.0.1:61208";
          version = 4;
          cpu = true;
          mem = true;
          cputemp = true;
          uptime = true;
          disk = "/";
        };
      }
    ];
    services = [
      {
        "Media" = [
          {
            "Jellyfin" = {
              href = "https://jellyfin.marcpartensky.com";
              description = "Movies and series";
              icon = "jellyfin.png";
              # HTTP probe on the local backend only: the public domain
              # sits behind the Sablier door (a probe there would wake the
              # pod every 30 s) and a frontend probe would only prove the
              # Pangolin edge answers. 127.0.0.1:8096 is the hostNetwork
              # NodePort, so the dot is red exactly when the pod is down.
              # `siteMonitor`, not `ping`: Homepage's `ping` is an ICMP
              # probe reduced to `new URL(h).hostname`, which would call
              # 127.0.0.1 alive whatever listens on the port.
              siteMonitor = "http://127.0.0.1:8096/System/Info/Public";
            };
          }
          {
            "Audiobookshelf" = {
              href = "https://audiobookshelf.marcpartensky.com";
              description = "Audiobooks";
              icon = "audiobookshelf.png";
            };
          }
          {
            "Sonarr" = {
              href = "https://sonarr.marcpartensky.com";
              description = "Series";
              icon = "sonarr.png";
            };
          }
          {
            "Radarr" = {
              href = "https://radarr.marcpartensky.com";
              description = "Movies";
              icon = "radarr.png";
            };
          }
          {
            "qBittorrent" = {
              href = "https://torrent.marcpartensky.com";
              description = "Downloads";
              icon = "qbittorrent.png";
            };
          }
          {
            "Navidrome" = {
              href = "https://navidrome.marcpartensky.com";
              description = "Music server";
              icon = "navidrome.png";
            };
          }
          {
            "Aonsoku" = {
              href = "https://music.marcpartensky.com";
              description = "Music web client";
              icon = "musicbrainz.png";
            };
          }
          {
            "Feishin" = {
              href = "https://feishin.marcpartensky.com";
              description = "Music client";
              icon = "feishin.png";
              # Local HTTP probe only, same reason as Jellyfin above: the
              # public domain is behind Pangolin SSO, so a probe there
              # never proves the container is up. 127.0.0.1:8101 is the
              # quadlet loopback publish.
              siteMonitor = "http://127.0.0.1:8101/";
            };
          }
          {
            "Immich" = {
              href = "https://immich.marcpartensky.com";
              description = "Photos and videos";
              icon = "si-immich";
            };
          }
          {
            "Octo" = {
              href = "https://octo.marcpartensky.com";
              description = "Subsonic proxy";
              icon = "mdi-music-note";
            };
          }
        ];
      }
      {
        "Files" = [
          {
            "Nextcloud" = {
              href = "https://cloud.marcpartensky.com";
              description = "Files and calendar";
              icon = "nextcloud.png";
            };
          }
          {
            "Syncthing" = {
              href = "https://syncthing.marcpartensky.com";
              description = "Device sync";
              icon = "syncthing.png";
            };
          }
          {
            "Fichier" = {
              href = "https://file.marcpartensky.com";
              description = "File manager";
              icon = "filebrowser.png";
            };
          }
          {
            "Droplify" = {
              href = "https://drop.marcpartensky.com";
              description = "File drop";
              icon = "dropbox.png";
            };
          }
          {
            "Shlink" = {
              href = "https://s.marcpartensky.com";
              description = "Short links and sharing";
              icon = "shlink.png";
            };
          }
          {
            "Shlink admin" = {
              href = "https://shlink.marcpartensky.com";
              description = "Links console";
              icon = "shlink.png";
            };
          }
          {
            "Wiki" = {
              href = "https://wiki.marcpartensky.com";
              description = "Knowledge base";
              icon = "wikijs.png";
            };
          }
        ];
      }
      {
        "Agent" = [
          {
            "Hermes" = {
              href = "https://hermes.marcpartensky.com";
              description = "Web interface";
              icon = "open-webui.png";
            };
          }
          {
            "Terminal" = {
              href = "https://terminal.marcpartensky.com";
              description = "Hermes terminal";
              icon = "terminal.png";
            };
          }
          {
            "Dashboard Hermes" = {
              href = "https://dash.marcpartensky.com";
              description = "Admin panel";
              icon = "open-webui.png";
            };
          }
          {
            "Hermes Mobile" = {
              href = "https://hermes-mobile.marcpartensky.com";
              description = "Pocket";
              icon = "android.png";
            };
          }
          {
            "Open Notebook" = {
              href = "https://notebook.marcpartensky.com";
              description = "AI notebooks";
              icon = "jupyter.png";
            };
          }
          {
            "Matrix" = {
              href = "https://matrix.marcpartensky.com";
              description = "Messaging";
              icon = "matrix.png";
            };
          }
          {
            "Usage LLM" = {
              href = "https://usage.marcpartensky.com";
              description = "OpenRouter costs";
              icon = "si-openrouter";
            };
          }
          {
            "Hermes Voice" = {
              href = "https://voice.marcpartensky.com";
              description = "Voice assistant";
              icon = "mdi-microphone";
            };
          }
          {
            "Thclaws" = {
              href = "https://thclaws.marcpartensky.com";
              description = "Agent harness";
              icon = "si-rust";
            };
          }
          {
            "Broker" = {
              href = "https://broker.marcpartensky.com";
              description = "Agent broker";
              icon = "mdi-swap-horizontal";
            };
          }
          {
            "Presence" = {
              href = "https://presence.marcpartensky.com";
              description = "Presence tracking";
              icon = "mdi-motion-sensor";
            };
          }
          {
            "Mnemo" = {
              href = "https://mnemo.marcpartensky.com";
              description = "Agent memory";
              icon = "mdi-brain";
            };
          }
          {
            "Kube" = {
              href = "https://kube.marcpartensky.com";
              description = "Cluster deployments";
              icon = "mdi-kubernetes";
            };
          }
        ];
      }
      {
        "Apps" = [
          {
            "City events" = {
              href = "https://event.marcpartensky.com";
              description = "NYC events";
              icon = "mdi-city-variant";
            };
          }
          {
            "Maps" = {
              href = "https://maps.marcpartensky.com";
              description = "Hiking maps";
              icon = "openstreetmap.png";
            };
          }
          {
            "UCPA" = {
              href = "https://ucpa.marcpartensky.com";
              description = "Ski stays";
              icon = "mdi-ski";
            };
          }
          {
            "Karaoke" = {
              href = "https://karaoke.marcpartensky.com";
              description = "Karaoke player";
              icon = "mdi-microphone-variant";
            };
          }
          {
            "Typer" = {
              href = "https://typer.marcpartensky.com";
              description = "Typing race";
              icon = "mdi-keyboard";
            };
          }
          {
            "Fin" = {
              href = "https://fin.marcpartensky.com";
              description = "Spending tracker";
              icon = "mdi-wallet";
            };
          }
          {
            "Finance" = {
              href = "https://finance.marcpartensky.com";
              description = "Finance dashboard";
              icon = "mdi-chart-line";
            };
          }
        ];
      }
      {
        "Development" = [
          {
            "Gitea" = {
              href = "https://git.marcpartensky.com";
              description = "Git forge";
              icon = "gitea.png";
            };
          }
          {
            "JupyterHub" = {
              href = "https://lab.marcpartensky.com";
              description = "Notebooks";
              icon = "jupyter.png";
            };
          }
          {
            "Winnie" = {
              href = "https://winnie.marcpartensky.com";
              description = "Application";
              icon = "vite.png";
            };
          }
          {
            "Winnie dev" = {
              href = "https://dev.winnie.marcpartensky.com";
              description = "Vite HMR";
              icon = "vite.png";
            };
          }
          {
            "Winnie API" = {
              href = "https://api.winnie.marcpartensky.com";
              description = "Backend";
              icon = "fastapi.png";
            };
          }
          {
            "RentScout" = {
              href = "https://rent.marcpartensky.com";
              description = "Rental listings";
              icon = "mdi-home";
            };
          }
          {
            "Backtest" = {
              href = "https://backtest.marcpartensky.com";
              description = "Stock backtest";
              icon = "mdi-chart-line";
            };
          }
          {
            "Option Pricer" = {
              href = "https://option-pricer.marcpartensky.com";
              description = "Option pricing";
              icon = "mdi-chart-line";
            };
          }
          {
            "Portfolio Optimizer" = {
              href = "https://portfolio-optimizer.marcpartensky.com";
              description = "Optimization";
              icon = "mdi-chart-donut";
            };
          }
          {
            "CV" = {
              href = "https://cv.marcpartensky.com";
              description = "Reactive Resume";
              icon = "reactive-resume.png";
            };
          }
          {
            "Windmill" = {
              href = "https://windmill.marcpartensky.com";
              description = "Jobs and scripts";
              icon = "windmill.png";
            };
          }
          {
            "Atlas" = {
              href = "https://atlas.marcpartensky.com";
              description = "Infra atlas";
              icon = "mdi-server-network";
            };
          }
        ];
      }
      {
        "Remote desktops" = [
          {
            "Kasm" = {
              href = "https://kasm.marcpartensky.com";
              description = "Remote desktop";
              icon = "kasm.png";
            };
          }
          {
            "Android" = {
              href = "https://android.marcpartensky.com";
              description = "Waydroid";
              icon = "android.png";
            };
          }
          {
            "VNC" = {
              href = "https://vnc.marcpartensky.com";
              description = "niri session";
              icon = "vnc.png";
            };
          }
          {
            "Termix" = {
              href = "https://termix.marcpartensky.com";
              description = "Terminal web UI";
              icon = "terminal.png";
            };
          }
        ];
      }
      {
        "System" = [
          {
            "Glances" = {
              href = "https://proc.marcpartensky.com";
              description = "Host metrics";
              icon = "glances.png";
            };
          }
          {
            "Zitadel" = {
              href = "https://auth.marcpartensky.com";
              description = "SSO";
              icon = "zitadel.png";
            };
          }
          {
            "Pangolin" = {
              href = "https://pangolin.marcpartensky.com";
              description = "Network tunnel";
              icon = "pangolin.png";
            };
          }
          {
            "Traefik" = {
              href = "https://traefik.marcpartensky.com";
              description = "Proxy VPS";
              icon = "traefik.png";
            };
          }
          {
            "Gotify" = {
              href = "https://gotify.marcpartensky.com";
              description = "Notifications";
              icon = "gotify.png";
            };
          }
          {
            "Anki" = {
              href = "https://anki.marcpartensky.com";
              description = "Card sync";
              icon = "anki.png";
            };
          }
          {
            "Vaultwarden" = {
              href = "https://vault";
              description = "Passwords";
              icon = "vaultwarden.png";
            };
          }
          {
            "Stalwart" = {
              href = "https://mail.marcpartensky.com";
              description = "Mail";
              icon = "mailcow.png";
            };
          }
          {
            "Mesh" = {
              href = "https://mesh.marcpartensky.com";
              description = "Tailnet nodes";
              icon = "tailscale.png";
            };
          }
          {
            "AdGuard" = {
              href = "https://adguard.marcpartensky.com";
              description = "DNS filtering";
              icon = "adguard-home.png";
            };
          }
          {
            "Zabbix" = {
              href = "https://zabbix.marcpartensky.com";
              description = "Monitoring";
              icon = "mdi-monitor-dashboard";
            };
          }
          {
            "Uptime Kuma" = {
              href = "https://uptime.marcpartensky.com";
              description = "Uptime monitoring";
              icon = "uptime-kuma.png";
            };
          }
          {
            "Homarr" = {
              href = "https://homarr.marcpartensky.com";
              description = "Dashboard";
              icon = "homarr.png";
            };
          }
        ];
      }
    ];
  };

  # ---- Sablier: on-demand instead of always-on ----------------------------
  # Homepage is a 124 MB Next.js process that marc opens for a couple of
  # minutes a few times a week (measured 10/11/2026), so it is the one
  # dashboard where the container-free path is honest: nothing is scheduled in
  # it, no session lives in it, stopping the unit loses NOTHING. The config is
  # regenerated from the store at every start.
  #
  # Which provider: Homepage is a systemd unit, not a container, and Sablier
  # runs ONE provider per process. The podman daemon (port 10000) cannot touch
  # it, so the door is carried by the second instance `sablier-systemd`
  # (port 10001), the same one that fronts the Kasm desktop.
  #
  # Chain: Pangolin resource homepage.marcpartensky.com -> 127.0.0.1:9080
  # (Sablier front) -> middleware sablier-sd-homepage -> door (this unit)
  # starts homepage-dashboard.service -> Traefik service `homepage` ->
  # 127.0.0.1:8672 (nginx vhost) -> 127.0.0.1:8612 (the app).
  # The tailnet name https://homepage takes the same hop and wakes it too.

  # Zero at boot: without this, the reachability of the dashboard costs 124 MB
  # all day and the door would guard a process that is always up.
  systemd.services.homepage-dashboard.wantedBy = lib.mkForce [];

  systemd.units."homepage-sablier.service" = {
    # Raw text on purpose, same reason as kasmvnc-sablier.service: Sablier reads
    # the labels from the unit FILE itself (a drop-in is invisible to it), and
    # nixpkgs' unitConfig writes every key into [Unit], so a nested
    # `unitConfig."X-Sablier"` dies at eval.
    text = ''
      [Unit]
      Description=Sablier door: start the Homepage dashboard on first request, stop it when idle

      [X-Sablier]
      Enable=true
      Group=homepage

      [Service]
      Type=oneshot
      RemainAfterExit=yes
      TimeoutStartSec=120
      TimeoutStopSec=60
      ExecStart=${doorStart}
      ExecStop=${doorStop}
    '';
    # enable = true so the file really lands in /etc/systemd/system (with
    # enable = false nixpkgs writes /dev/null and Sablier has nothing to read).
    # No [Install] and no wantedBy: the door stays inactive until Sablier
    # starts it, which is the asleep state.
    enable = true;
  };

  # `homepage` is the modules/intra-hosts.nix name of this service (-> 8672).
  # publicHost adds the loopback router newt targets on the Sablier front.
  services.sablier.systemdFrontedServices.homepage = {
    group = "homepage";
    unit = "homepage-sablier.service";
    displayName = "Homepage (dashboard)";
    publicHost = domain;
    # A page load is a burst of requests, then nothing: 5 min of silence means
    # the tab is closed, and the app stops. Opening the URL again costs ~5 s.
    sessionDuration = "5m";
  };

  services.nginx.virtualHosts."${domain}" = {
    listen = [{
      addr = "127.0.0.1";
      port = port;
    }];
    serverName = domain;
    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString appPort}";
      proxyWebsockets = true;
    };
  };
}
