# Homepage (gethomepage.dev): Next.js, widgets, YAML config in the flake.
{
  lib,
  pkgs,
  ...
}: let
  domain = "homepage.marcpartensky.com";
  appPort = 8612;
  port = 8672;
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
              href = "https://vault.marcpartensky.com";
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
