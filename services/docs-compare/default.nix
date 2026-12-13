# services/docs-compare/default.nix
# Comparison of documentation platforms for the "Accelerators 2016-2026" report.
#
# The same content (10 Markdown pages + 4 self-contained animated chart pages)
# rendered by five different generators, plus the comparison hub:
#
#   docs.marcpartensky.com        hub (measurements, comparison table)      127.0.0.1:8910
#   mdbook.marcpartensky.com      mdBook                                 127.0.0.1:8911
#   mkdocs.marcpartensky.com      MkDocs Material                        127.0.0.1:8912
#   starlight.marcpartensky.com   Astro Starlight                        127.0.0.1:8913
#   docusaurus.marcpartensky.com  Docusaurus 3                           127.0.0.1:8914
#   ref.marcpartensky.com         home-grown generator (reference)       127.0.0.1:8915
#   wiki.marcpartensky.com        Wiki.js 3                              127.0.0.1:8916
#
# The builds are produced outside Nix (each tool has its own toolchain: cargo for
# mdBook, python for MkDocs, node for Starlight and Docusaurus, home-grown python
# for the reference) then placed in /var/lib/docs-compare. Nix therefore only owns
# the service and the routing: regenerating a site does not require a rebuild.
#
# Constraints that explain the shape:
# - the roots are under /var/lib/docs-compare (0755) and not under
#   /var/lib/hermes (0770): the nginx user cannot traverse the latter.
# - each site has its own port and its own domain, no URL prefix:
#   Starlight and Docusaurus generate absolute paths (/assets/...), which
#   would break under a sub-directory without reconfiguring their `base`.
# - nginx listens on loopback only: only newt (which runs on tower)
#   reaches the vhosts, nothing is open to the LAN.
# - Pangolin SSO disabled: the content is public (it is already on droplify) and
#   a login redirect would break the clients that follow the links.
{
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  root = "/var/lib/docs-compare";

  # sub-directory of the root -> loopback port
  sites = {
    hub = 8910;
    mdbook = 8911;
    mkdocs = 8912;
    starlight = 8913;
    docusaurus = 8914;
    ref = 8915;
  };

  staticVhost = name: port: {
    services.nginx.virtualHosts."docs-compare-${name}" = {
      listen = [
        {
          addr = "127.0.0.1";
          inherit port;
        }
      ];
      root = "${root}/${name}";

      # try_files jumps to $uri/: nginx then builds a 301 to the absolute
      # URL putting its listening port and scheme (http) in it, so
      # /docs/returns went to http://host:8914/docs/returns/. Behind
      # Pangolin, the only correct form is a RELATIVE redirect.
      extraConfig = ''
        absolute_redirect off;
        port_in_redirect off;
      '';

      # mdBook and Starlight serve directories (.../03-returns/), Docusaurus
      # and the home-grown generator serve .html files: all three forms pass.
      locations."/" = {
        tryFiles = "$uri $uri/ $uri.html $uri/index.html =404";
        extraConfig = ''
          # the pages carry chart iframes: no aggressive cache,
          # a rebuild must be visible immediately
          add_header Cache-Control "no-cache" always;
          add_header X-Content-Type-Options "nosniff" always;
        '';
      };
    };
  };
  # Wiki.js 3 reads /wiki/config.yml: we generate it in the store rather than
  # placing it by hand in /var/lib, so it is reproducible and versioned here.
  wikiConfig = pkgs.writeText "wikijs-cmp-config.yml" ''
    port: 8916
    bindIP: 127.0.0.1
    db:
      host: '127.0.0.1'
      port: 5432
      user: 'wikijs_cmp'
      pass: 'wikijs_cmp'
      db: 'wikijs_cmp'
      schema: public
      # Cleartext, and it is the only loopback client still allowed to be:
      # Wiki.js 3 answers "Failed query: SELECT 1 + 1" as soon as ssl is on,
      # with NODE_EXTRA_CA_CERTS, with NODE_TLS_REJECT_UNAUTHORIZED=0, and with
      # both (measured 07/12/2026: the same DSN over TLS works from psql, so the
      # failure is inside the image). pg_hba keeps a named exception for this
      # role until the image can do TLS.
      ssl: false
    logLevel: info
    logFormat: default
    dataPath: /wiki/data
    scheduler:
      workers: 2
  '';

in {
  config = lib.mkMerge (
    [
      # root of the builds, editable by the agent (hermes) without sudo
      {
        systemd.tmpfiles.rules = [
          "d ${root} 0755 hermes hermes -"
          # Wiki.js runs as `node` (uid 1000) in the image: without this it cannot
          # write /wiki/data/cache (EACCES "mkdir /wiki/data/cache" at boot),
          # hence no icon cache nor page rendering.
          "d /var/lib/wikijs 0755 1000 1000 -"
        ];
      }

      # Wiki.js 3: the only "wiki" option deployed, because it is the only one
      # that brings OIDC, MCP and Postgres at once. What the comparison must
      # show: its sanitizer strips the chart <iframe>s, so the
      # chart pages there lose the animation that the generators keep.
      # Local Postgres in trust on 127.0.0.1 (cf. services/postgres): no
      # password to manage for a database that only serves this demo.
      {
        services.postgresql.ensureDatabases = ["wikijs_cmp"];
        services.postgresql.ensureUsers = [
          {
            name = "wikijs_cmp";
            ensureDBOwnership = true;
          }
        ];

        # Wiki.js 3 in k3s, scaled to zero by Sablier (services/sablier,
        # provider `kubernetes`): ~290 MB of RSS for a page opened a few times
        # a week. The door wakes it on the first request.
        #
        # Shape: upstream image (ghcr.io/requarks/wiki:3, no rebuild),
        # hostNetwork so the app keeps binding 127.0.0.1:8916 from config.yml
        # and still reaches Postgres on 127.0.0.1:5432 with the cleartext
        # exception pg_hba already carries for this role. State: /var/lib/wikijs
        # (uid 1000, the image's `node`) and /wiki/config.yml from the store.
        services.k3s.manifests.wikijs-cmp = lib.mkIf (options.services ? k3s) {
          target = "wikijs-cmp.yaml";
          content = [
            {
              apiVersion = "v1";
              kind = "Namespace";
              metadata.name = "wiki";
            }
            {
              apiVersion = "apps/v1";
              kind = "Deployment";
              metadata = {
                name = "wikijs";
                namespace = "wiki";
                labels = {
                  app = "wikijs";
                  # Always on, deliberately NOT a Sablier workload (09/12/2026).
                  # The `sablierapp.dev/*` labels made the daemon fight whoever
                  # woke the wiki: `auto-stop-externally-started` scaled it to 0
                  # while a monitor probing the domain scaled it back up, 1390
                  # "externally started instance detected, stopping" between
                  # 08:00 and 09:26, i.e. a wiki that was booting or dead all
                  # morning. The wiki is a doc site marc opens at any time, a
                  # 15 min sleep serves nothing, and the couple hundred MB it
                  # holds are noise on a 62 GB host.
                };
              };
              spec = {
                replicas = 1;
                # hostNetwork: two pods cannot hold the same host port, a
                # RollingUpdate would deadlock in CrashLoop.
                strategy.type = "Recreate";
                selector.matchLabels.app = "wikijs";
                template = {
                  metadata.labels.app = "wikijs";
                  spec = {
                    hostNetwork = true;
                    dnsPolicy = "ClusterFirstWithHostNet";
                    # Wiki.js runs as `node` (uid 1000) in the image: without
                    # this it cannot mkdir /wiki/data/cache at boot.
                    securityContext = {
                      runAsUser = 1000;
                      runAsGroup = 1000;
                      fsGroup = 1000;
                    };
                    containers = [
                      {
                        name = "wikijs";
                        # Docker Hub, pinned to the exact version the podman
                        # container ran (3.8.1): the GHCR blob CDN is unusable
                        # from tower (its IPv6 address resets every connection,
                        # the kubelet pull looped on ErrImagePull). Same upstream
                        # image, same tag, Docker Hub serves it over IPv4.
                        image = "docker.io/requarks/wiki:3.8.1";
                        imagePullPolicy = "IfNotPresent";
                        # `node --no-node-snapshot`: the image's embedded V8
                        # startup snapshot is unusable under runc on this host
                        # ("Failed to load the startup snapshot because it was
                        # built with architecture x64 and the architecture is
                        # x64" then SIGSEGV 139), while the same image starts
                        # fine under podman/crun. Boot without the snapshot costs
                        # a second of startup and fixes the crashloop.
                        args = [
                          "node"
                          "--no-node-snapshot"
                          "--no-experimental-webstorage"
                          "backend"
                        ];
                        env = [
                          {
                            name = "TZ";
                            value = "America/New_York";
                          }
                        ];
                        ports = [
                          {
                            name = "http";
                            containerPort = 8916;
                            hostPort = 8916;
                          }
                        ];
                        volumeMounts = [
                          {
                            name = "config";
                            mountPath = "/wiki/config.yml";
                            readOnly = true;
                          }
                          {
                            name = "data";
                            mountPath = "/wiki/data";
                          }
                        ];
                        # Sablier reports the workload ready from this probe:
                        # the first request of a wake must land on a serving
                        # wiki, not on a booting one.
                        readinessProbe = {
                          httpGet = {
                            path = "/";
                            port = 8916;
                            scheme = "HTTP";
                            # config.yml binds the wiki to 127.0.0.1, not to
                            # 0.0.0.0: a probe without an explicit host dials the
                            # pod IP (192.168.1.44:8916) and gets ECONNREFUSED
                            # forever, so the Deployment never reaches
                            # readyReplicas and the Sablier door never opens.
                            host = "127.0.0.1";
                          };
                          initialDelaySeconds = 5;
                          periodSeconds = 10;
                          timeoutSeconds = 3;
                          failureThreshold = 18;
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
                        name = "config";
                        hostPath = {
                          path = "${wikiConfig}";
                          type = "File";
                        };
                      }
                      {
                        name = "data";
                        hostPath = {
                          path = "/var/lib/wikijs";
                          type = "Directory";
                        };
                      }
                    ];
                  };
                };
              };
            }
          ];
        };

        services.sablier.kubernetesFrontedServices.wiki = {
          displayName = "Wiki";
          publicHost = "wiki.marcpartensky.com";
          intraName = "wiki";
          target = "http://127.0.0.1:8916";
          # The deployment is always on (no sablierapp.dev labels any more), so
          # there is nothing to wake: keep the loopback router that serves the
          # public host, drop the middleware and the waiting page with it.
          wake = false;
          # A wiki visit is a reading session: a quarter of an hour of silence.
          sessionDuration = "15m";
        };
      }
    ]
    ++ map (n: staticVhost n sites.${n}) (builtins.attrNames sites)
  );
}
