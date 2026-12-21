# Guest Hermes agents for Anna and Yves, exposed to the Hermes Mobile app.
#
# Real OS-level isolation, not just a Hermes profile:
#   - each agent runs under its own system user (anna, yves);
#   - HERMES_HOME = /var/lib/<name>/.hermes: separate state.db, memory,
#     skills and sessions;
#   - /var/lib/hermes (marc's default profile) is 2770 hermes:hermes, so it
#     stays unreadable by the guests; no sops secrets, no SSH key, no sudo,
#     no extra groups;
#   - writes are confined to the guest home (ProtectSystem=strict +
#     ReadWritePaths);
#   - dangerous toolsets are disabled in the managed config.yaml: terminal,
#     file, code_execution, browser, computer_use, delegation, cronjob,
#     connections, image/video gen, tts/stt, etc. What remains: web, vision,
#     memory, todo, session_search, clarify.
#
# Chain: Pangolin (hermes-anna / hermes-yves.marcpartensky.com, SSO off)
#        -> newt (tower site)
#        -> 127.0.0.1:<proxy> (nginx, Host rewrite)
#        -> 127.0.0.1:<backend> (hermes serve --isolated, as <name>).
#
# Basic-auth credentials live outside the Nix store in
# /var/lib/hermes/guests/<name>/mobile-serve.env (0400 hermes, read by
# systemd before the privilege drop). The LLM key is the admin DeepSeek
# dotenv already materialized by sops (/run/secrets/hermes_deepseek_env,
# root 0400): systemd reads it before dropping to the guest user, so no
# key is duplicated and there is a single rotation point.
#
# The uids/gids are pinned to the values of the homes left on disk by the
# first incarnation of these guests (anna 967/959, yves 966/958), so the
# existing state.db and memories stay readable without a recursive chown.
# The activation script still re-chowns the tree, which covers a fresh
# host where the numbers would be free for anyone.
{
  config,
  lib,
  pkgs,
  ...
}: let
  guests = {
    anna = {
      backendPort = 9211;
      proxyPort = 9212;
      domain = "hermes-anna.marcpartensky.com";
      uid = 967;
      gid = 959;
    };
    yves = {
      backendPort = 9213;
      proxyPort = 9214;
      domain = "hermes-yves.marcpartensky.com";
      uid = 966;
      gid = 958;
    };
  };

  guestConfig = pkgs.writeText "hermes-guest-config.yaml" ''
    model:
      base_url: https://api.deepseek.com/v1
      default: deepseek-flash
      context_length: 1048576
      provider: deepseek
      supports_vision: true
    agent:
      max_turns: 40
      disabled_toolsets:
        - terminal
        - file
        - code_execution
        - browser
        - computer_use
        - delegation
        - cronjob
        - connections
        - image_gen
        - video
        - video_gen
        - x_search
        - tts
        - stt
        - kanban
        - homeassistant
        - spotify
        - yuanbao
        - a2a
  '';

  mkGuest = name: guest: let
    # Managed mode (the .managed marker) makes Hermes refuse to create a
    # missing home skeleton, so the directories and the managed config are
    # (re)installed at every start, as the guest user.
    preScript = pkgs.writeShellScript "hermes-${name}-pre" ''
      set -eu
      ${pkgs.coreutils}/bin/install -d -m 0700 \
        /var/lib/${name}/.hermes \
        /var/lib/${name}/.hermes/cron \
        /var/lib/${name}/.hermes/sessions \
        /var/lib/${name}/.hermes/logs \
        /var/lib/${name}/.hermes/logs/curator \
        /var/lib/${name}/.hermes/memories \
        /var/lib/${name}/.hermes/pairing \
        /var/lib/${name}/.hermes/hooks \
        /var/lib/${name}/.hermes/image_cache \
        /var/lib/${name}/.hermes/audio_cache \
        /var/lib/${name}/.hermes/skills
      ${pkgs.coreutils}/bin/install -m 0600 ${guestConfig} /var/lib/${name}/.hermes/config.yaml
      echo nixos > /var/lib/${name}/.hermes/.managed
    '';
  in {
    users.groups.${name}.gid = guest.gid;

    users.users.${name} = {
      isSystemUser = true;
      uid = guest.uid;
      group = name;
      home = "/var/lib/${name}";
      createHome = true;
      description = "Hermes agent for ${name} (mobile app only)";
    };

    # The homes predate the users (uids were orphaned when the module was
    # dropped): hand the whole tree back to the guest, every switch.
    system.activationScripts."hermes-${name}-home" =
      lib.stringAfter ["users"] ''
        ${pkgs.coreutils}/bin/chown -R ${name}:${name} /var/lib/${name} 2>/dev/null || true
      '';

    systemd.tmpfiles.rules = [
      "d /var/lib/${name} 0700 ${name} ${name} -"
      "d /var/lib/${name}/.hermes 0700 ${name} ${name} -"
      "C /var/lib/${name}/.hermes/config.yaml 0600 ${name} ${name} - ${guestConfig}"
      "f /var/lib/${name}/.hermes/.managed 0644 ${name} ${name} - nixos"
    ];

    systemd.services."hermes-${name}-serve" = {
      description = "Hermes serve (profile ${name}): ${name}'s agent for the mobile app";
      wantedBy = ["multi-user.target"];
      after = ["network.target"];
      serviceConfig = {
        User = name;
        Group = name;
        WorkingDirectory = "/var/lib/${name}";
        Environment = [
          "HERMES_HOME=/var/lib/${name}/.hermes"
          "HERMES_REAL_HOME=/var/lib/${name}"
          "HOME=/var/lib/${name}"
          # Interpreter hooks (MCP schema cache, prompt.history backport): must
          # precede the wrapper's own PYTHONPATH entries for `site` to import them.
          "PYTHONPATH=${config.services.hermes.hooksSitePackages}"
        ];
        EnvironmentFile = [
          config.sops.secrets."hermes_deepseek_env".path
          "/var/lib/hermes/guests/${name}/mobile-serve.env"
        ];
        ExecStartPre = preScript;
        ExecStart = "${config.services.hermes-agent.package}/bin/hermes serve --isolated --port ${toString guest.backendPort} --host 127.0.0.1";
        Restart = "on-failure";
        RestartSec = 5;

        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = false;
        ReadWritePaths = ["/var/lib/${name}"];
        CapabilityBoundingSet = "";
        AmbientCapabilities = "";
        UMask = "0077";
      };
    };

    services.nginx.virtualHosts."hermes-${name}-proxy" = {
      listen = [
        {
          addr = "127.0.0.1";
          port = guest.proxyPort;
        }
      ];
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString guest.backendPort}";
        proxyWebsockets = true;
        extraConfig = ''
          proxy_set_header Host 127.0.0.1:${toString guest.backendPort};
          proxy_set_header X-Forwarded-Proto https;
          proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
          proxy_read_timeout 3600s;
          proxy_send_timeout 3600s;
          proxy_buffering off;
          # Catppuccin Mocha lavender accent on the login page (the shipped
          # #ffac02 orange is hardcoded upstream). HTML only.
          proxy_set_header Accept-Encoding "";
          sub_filter_types text/html;
          sub_filter '#ffac02' '#b4befe';
          sub_filter_once off;
        '';
      };
      # No remote shell, no filesystem/git/ops API: the backend would
      # otherwise expose a full PTY and /proc/self/environ (the provider
      # key of the process) to the guest. Block the whole families.
      locations."~ ^/api/(pty|host-terminal|files|fs|git|ops|local-models|delegation)(/|$)" = {
        return = "403";
      };
    };

    services.newt.blueprint.proxy-resources."hermes-${name}" = {
      name = "hermes-${name}";
      protocol = "http";
      full-domain = guest.domain;
      targets = [
        {
          hostname = "127.0.0.1";
          port = guest.proxyPort;
          method = "http";
          healthcheck = {
            enabled = true;
            hostname = "127.0.0.1";
            port = guest.proxyPort;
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

    assertions = [
      {
        assertion = !(lib.elem guest.backendPort config.networking.firewall.allowedTCPPorts);
        message = "hermes-guests: port ${toString guest.backendPort} (${name}'s agent API) must not be opened in the firewall.";
      }
      {
        assertion = !(lib.elem guest.proxyPort config.networking.firewall.allowedTCPPorts);
        message = "hermes-guests: port ${toString guest.proxyPort} (${name}'s proxy) must not be opened in the firewall.";
      }
    ];
  };
in {
  config = lib.mkIf config.services.hermes-agent.enable (lib.mkMerge (lib.mapAttrsToList mkGuest guests));
}
