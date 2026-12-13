# services/thclaws/default.nix
#
# thClaws: agent harness in Rust (GUI + CLI + webapp from a single binary).
# The package comes from the project flake /home/marc/git/thclaws (prebuilt binary
# repackaged with autoPatchelf); here we only declare the service.
#
# EXPOSURE (selfhosted-remote-access skill): thClaws has NO
# authentication of its own. Measurement on 13/11/2026 of 0.156.0: `GET /` returns
# 200 without a token, even with THCLAWS_SERVE_TOKEN set in the environment. The UI
# gives full bash access, so:
#   - port 8453 is NOT in networking.firewall.allowedTCPPorts: the LAN
#     (wlan0) is closed, only the trusted interfaces (tailscale0, ygg, lo)
#     pass;
#   - public access goes through Pangolin with SSO (resource `thclaws` in
#     services/newt): it is Pangolin that carries the Zitadel OIDC, not thClaws;
#   - the tailnet is the direct path, without application auth (WireGuard
#     identity). This is a deliberate choice: whoever is on the tailnet drives
#     the agent.
#
# Postgres: not applicable. thClaws has no database, its state is on disk
# (.thclaws/ in the root directory: JSONL sessions, settings, KMS). The
# StateDirectory /var/lib/thclaws is therefore the only persistence to back up.
{
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  # PURE EVAL: the package must come from the repo, not from an absolute path outside the
  # flake (a `callPackage /home/marc/git/thclaws/package.nix` breaks pure eval
  # with "cannot access absolute path"). ./package.nix is a synchronized copy
  # of the project flake, cf the header of this file.
  thclaws = pkgs.callPackage ./package.nix { };

  envFile = "/run/thclaws/env";
  # thClaws itself only listens on loopback: nginx sits in front on PORT and
  # injects the Hermes Desktop theme (see the vhost below). Keeping the public
  # port at 8453 means Pangolin/newt, its healthcheck and the tailnet fallback
  # path need no change.
  port = 8453;
  internalPort = 18453;
in {
  # thClaws reads its keys either from the OS keychain (absent in headless), or from
  # environment variables. We extract only marc's three providers from
  # hermes's .env (same mechanism as winnie-ingest-env): nothing
  # sensitive goes into the store, and the file stays at 0640 under /run.
  systemd.services.thclaws-env = {
    description = "Extract provider keys for thClaws";
    wantedBy = ["multi-user.target"];
    before = ["thclaws.service"];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -e
      install -d -m 0750 -o hermes -g hermes /run/thclaws
      umask 0027
      : > ${envFile}
      for key in DEEPSEEK_API_KEY OPENROUTER_API_KEY KIMI_API_KEY; do
        ${pkgs.gnugrep}/bin/grep -E "^''${key}=" /var/lib/hermes/.hermes/.env >> ${envFile} || true
      done
      chown hermes:hermes ${envFile}
      chmod 0640 ${envFile}
    '';
  };

  systemd.services.thclaws = {
    description = "thClaws agent harness (webapp)";
    # NO LONGER A SYSTEMD UNIT: the pod below serves the app. The unit is
    # masked rather than merely unwantted, because a unit that still exists is
    # never stopped by nixos-rebuild (and its Restart=always would bring it
    # back): `enable = false` removes the file, which stops it on the switch.
    # Undo: set it true and `systemctl start thclaws` for a debug session.
    enable = lib.mkForce false;
    after = ["network-online.target" "thclaws-env.service"];
    wants = ["network-online.target" "thclaws-env.service"];

    environment = {
      # Behind the authenticating reverse proxy (Pangolin/badger): this is the
      # mode intended by upstream for this setup.
      THCLAWS_SERVE_BEHIND_PROXY = "1";
      THCLAWS_EXTERNAL_URL = "https://thclaws.marcpartensky.com";
    };

    serviceConfig = {
      Type = "simple";
      User = "hermes";
      Group = "hermes";
      # Root of the agent's file sandbox (ch.3 of the manual: all the
      # read/write/edit/bash tools are confined to this directory).
      StateDirectory = "thclaws";
      StateDirectoryMode = "0750";
      WorkingDirectory = "/var/lib/thclaws";
      EnvironmentFile = envFile;
      # StateDirectory creates /var/lib/thclaws, but systemd resolves
      # WorkingDirectory at the moment of chdir: we create it explicitly beforehand.
      ExecStartPre = "+${pkgs.coreutils}/bin/mkdir -p /var/lib/thclaws";
      ExecStart = "${thclaws}/bin/thclaws --serve --port ${toString internalPort} --bind 127.0.0.1";
      Restart = "always";
      RestartSec = 5;
      TimeoutStopSec = 20;
      KillMode = "mixed";

      # The agent must be able to launch marc's system commands (including
      # `sudo nixos-rebuild`, NOPASSWD on hermes side): no NoNewPrivileges.
      NoNewPrivileges = false;
      PrivateTmp = true;
      ProtectHome = false;
      ProtectSystem = false;
    };
  };

  # Hermes Desktop theme. thClaws has no theme hook and no custom-CSS setting:
  # its whole palette lives in `:root[data-theme=dark]{--bg-primary:...}` inside
  # the binary's single HTML document. So nginx rewrites that one document on
  # the fly and links a stylesheet we own; no file of the package is patched and
  # an upstream bump cannot break the theme.
  #
  # Same technique as modules/nixos/nginx/adguard-theme. Two pitfalls:
  #   - the anchor must NOT be `</head>`: the JS bundle is one huge module
  #     script inside <head> and contains its own "</head>" template strings, so
  #     a </head> filter rewrites a JS literal and silently does nothing;
  #   - Accept-Encoding must be stripped upstream, otherwise thClaws answers
  #     gzipped and sub_filter has nothing to match.
  services.nginx.virtualHosts."thclaws" = {
    # TLS is terminated by Pangolin/newt: plain HTTP here. Same shape as
    # modules/nixos/nginx/adguard-theme (no IPv6 listen: nothing reaches it).
    listen = [
      {
        addr = "0.0.0.0";
        port = port;
        ssl = false;
      }
    ];

    locations = {
      "/" = {
        proxyPass = "http://127.0.0.1:${toString internalPort}";
        # chat + terminal are WebSockets; without this the UI stays mute.
        proxyWebsockets = true;
        extraConfig = ''
          # thClaws refuses a non-loopback Host AND Origin ("403 non-loopback
          # Host/Origin"): it guards against DNS rebinding and cross-site WS
          # hijacking. Bound to 127.0.0.1 it only trusts localhost, so nginx
          # rewrites both headers. These override the ones set by
          # recommendedProxySettings / sent by the browser.
          proxy_set_header Host "127.0.0.1:${toString internalPort}";
          proxy_set_header Origin "http://127.0.0.1:${toString internalPort}";
          proxy_set_header Accept-Encoding "";
          sub_filter_once on;
          sub_filter '<meta charset="UTF-8" />' '<link rel="stylesheet" href="/__hermes-desktop.css"><meta charset="UTF-8" />';
        '';
      };

      # Served by nginx from the repo, not by thClaws.
      "= /__hermes-desktop.css" = {
        alias = ./hermes-desktop.css;
        extraConfig = ''
          default_type text/css;
          # `expires` rather than `add_header`: a nested add_header would drop the
          # parent's headers, and nginx's config check refuses that at build time.
          expires 10m;
        '';
      };
    };
  };

  # ---------------------------------------------------------------------------
  # k3s workload, scaled to zero by Sablier
  # ---------------------------------------------------------------------------
  # 510 MB of harness for sessions that are minutes long, a few times a day.
  # The webapp becomes a k3s Deployment on hostNetwork, behind nginx as before
  # (the theme rewrite is a nginx concern, not an app one), and Sablier scales
  # it to zero after 15 idle minutes.
  #
  # WHAT THE CONTAINER CANNOT DO, said plainly: thClaws tools (bash, read/write,
  # edit) execute INSIDE the pod, against the store/binutils PATH exported
  # below and the sandbox root /var/lib/thclaws. What it loses compared to the
  # systemd unit: `sudo nixos-rebuild` and marc's other system commands, and git
  # pushes that need his SSH agent. If a session needs those, it is a Hermes
  # session, not a thClaws one.
  #
  # State stays on the host: /var/lib/thclaws holds the JSONL sessions, the
  # settings and the KMS, so a pod recreated by Sablier resumes the same
  # conversations. The provider keys come from the oneshot thclaws-env, which
  # keeps writing /run/thclaws/env at boot (0640 hermes).
  services.k3s.manifests.thclaws = lib.mkIf (options.services ? k3s) {
    target = "thclaws.yaml";
    content = [
      {
        apiVersion = "v1";
        kind = "Namespace";
        metadata.name = "thclaws";
      }
      {
        apiVersion = "apps/v1";
        kind = "Deployment";
        metadata = {
          name = "thclaws";
          namespace = "thclaws";
          labels = {
            app = "thclaws";
            "sablierapp.dev/enable" = "true";
            "sablierapp.dev/group" = "thclaws";
          };
        };
        spec = {
          replicas = 1;
          strategy.type = "Recreate";
          selector.matchLabels.app = "thclaws";
          template = {
            metadata.labels.app = "thclaws";
            spec = {
              hostNetwork = true;
              dnsPolicy = "ClusterFirstWithHostNet";
              # hermes=988, hermes group=982: owner of /var/lib/thclaws and of
              # the extracted key file.
              securityContext = {
                runAsUser = 988;
                runAsGroup = 982;
                fsGroup = 982;
              };
              containers = [
                {
                  name = "thclaws";
                  # debian and not alpine: the binary spawns `bash -lc` for its
                  # bash tool, and alpine only ships busybox ash.
                  image = "debian:12-slim";
                  imagePullPolicy = "IfNotPresent";
                  command = [
                    "/bin/bash"
                    "-c"
                    "set -a; . /run/thclaws/env; set +a; exec ${thclaws}/bin/thclaws --serve --port ${toString internalPort} --bind 127.0.0.1"
                  ];
                  workingDir = "/var/lib/thclaws";
                  env = [
                    {
                      name = "HOME";
                      value = "/var/lib/thclaws";
                    }
                    {
                      name = "THCLAWS_SERVE_BEHIND_PROXY";
                      value = "1";
                    }
                    {
                      name = "THCLAWS_EXTERNAL_URL";
                      value = "https://thclaws.marcpartensky.com";
                    }
                    # What the bash tool sees. Everything is a store path, so
                    # it is the same git/ripgrep/jq as on the host; the
                    # NixOS-wide /run/current-system/sw/bin is deliberately NOT
                    # mounted (that is the host's whole toolset, not a sandbox).
                    {
                      name = "PATH";
                      value = lib.concatMapStringsSep ":" (p: "${p}/bin") [
                        pkgs.bash
                        pkgs.coreutils
                        pkgs.git
                        pkgs.ripgrep
                        pkgs.findutils
                        pkgs.gnugrep
                        pkgs.gnused
                        pkgs.jq
                        pkgs.curl
                      ];
                    }
                  ];
                  ports = [
                    {
                      name = "http";
                      containerPort = internalPort;
                      hostPort = internalPort;
                    }
                  ];
                  volumeMounts = [
                    {
                      name = "store";
                      mountPath = "/nix/store";
                      readOnly = true;
                    }
                    {
                      name = "state";
                      mountPath = "/var/lib/thclaws";
                    }
                    {
                      name = "env";
                      mountPath = "/run/thclaws/env";
                      readOnly = true;
                    }
                  ];
                  readinessProbe = {
                    exec.command = [
                      "${pkgs.curl}/bin/curl"
                      "-fsS"
                      "-o"
                      "/dev/null"
                      "http://127.0.0.1:${toString internalPort}/"
                    ];
                    initialDelaySeconds = 3;
                    periodSeconds = 10;
                    timeoutSeconds = 3;
                    failureThreshold = 12;
                  };
                  resources = {
                    requests = {
                      cpu = "50m";
                      memory = "128Mi";
                    };
                    limits.memory = "1Gi";
                  };
                }
              ];
              volumes = [
                {
                  name = "store";
                  hostPath = {
                    path = "/nix/store";
                    type = "Directory";
                  };
                }
                {
                  name = "state";
                  hostPath = {
                    path = "/var/lib/thclaws";
                    type = "Directory";
                  };
                }
                {
                  name = "env";
                  hostPath = {
                    path = "/run/thclaws/env";
                    type = "File";
                  };
                }
              ];
            };
          };
        };
      }
    ];
  };

  # The target is nginx (8453), not the app port: the desktop theme rewrite
  # lives there and must run for the first byte after a wake.
  services.sablier.kubernetesFrontedServices.thclaws = {
    displayName = "thClaws";
    publicHost = "thclaws.marcpartensky.com";
    intraName = "thclaws";
    target = "http://127.0.0.1:${toString port}";
    sessionDuration = "15m";
  };

  services.newt.blueprint.proxy-resources.thclaws.targets = lib.mkForce [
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
}
