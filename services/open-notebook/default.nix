# services/open-notebook/default.nix
# Open Notebook (github.com/lfnovo/open-notebook), FOSS clone of NotebookLM,
# on notebook.marcpartensky.com: sources, chat with citations, multi-voice podcasts.
#
# No nixpkgs package (Python/FastAPI + Next.js + SurrealDB): OCI containers on
# k3s via services.k3sApps, one pod with an `extraContainers` sibling for
# SurrealDB (migrated off podman on 09/12/2026).
#
# Network and ports (real tower constraints, verified):
#   - both containers share the pod's network namespace (hostNetwork = false),
#     so the app reaches SurrealDB on the pod's OWN loopback,
#     ws://127.0.0.1:8000/rpc, and nothing is ever published on the host for it;
#   - the container's UI (8502) and API (5055) are published on loopback on
#     8556 and 9601 (8502 and 8000 are taken on tower). 8556 shows nothing in
#     `ss -ltn`: the portmap CNI publishes it with iptables rules, so test it
#     with curl, not with a listener check;
#   - public exposure only via Pangolin/newt, behind Zitadel SSO, and the pod
#     sleeps between sessions (Sablier, group `notebook`): wake time ~15 s.
#
# UI PORT MOVED FROM 8555 TO 8556 ON 17/11/2026 (night repair): 8555 is
# continuously occupied by a process not declared in this flake (neither the
# Android emulator -- confirmed in crash-loop even before launching qemu, cf.
# services/android-capture -- nor a known podman container). The bind 8555
# failed on every attempt (`listen tcp4 127.0.0.1:8555: bind: address
# already in use`), hence the permanent start-limit-hit. Moving the port is the
# safe fix, without depending on the squatter's identity.
{ config, lib, pkgs, ... }:
let
  portUi  = 8556;   # host -> 8502 (UI)
  portApi = 9601;   # host -> 5055 (REST API, loopback only, Hermes tooling)

  # Target of the bridge to Audiobookshelf: podcast library "Voix IA" and its
  # root folder, as read on the instance (GET /api/libraries).
  absLibraryId = "fc2a9873-12cf-4588-aff7-63a94ba50840";
  absFolderId  = "58896995-e385-40ff-9c3d-a9769965eb5c";
  absTitle     = "Open Notebook";

  absSync = pkgs.writers.writePython3Bin "on-abs-sync" {
    flakeIgnore = [ "E501" "W503" "E265" ];
  } (builtins.readFile ./abs_sync.py);
in
{
  # Key that encrypts the provider keys (OpenRouter, etc.) stored in the app.
  sops.secrets."open-notebook/encryption_key" = {
    sopsFile = ../../secrets/open-notebook.yml;
  };

  # SurrealDB keeps its root:root credentials: it lives in the pod's own
  # network namespace, is never published on the host, and the app is behind
  # SSO. The sops secret therefore only carries the application encryption key.
  sops.templates."open-notebook.env" = {
    mode = "0400";
    content = ''
      OPEN_NOTEBOOK_ENCRYPTION_KEY=${config.sops.placeholder."open-notebook/encryption_key"}
      SURREAL_URL=ws://127.0.0.1:8000/rpc
      SURREAL_USER=root
      SURREAL_PASSWORD=root
      SURREAL_NAMESPACE=open_notebook
      SURREAL_DATABASE=open_notebook
    '';
  };

  systemd.tmpfiles.rules = [
    "d /var/lib/open-notebook 0755 root root -"
    "d /var/lib/open-notebook/surreal 0755 root root -"
    # 0777: the internal uid of the open_notebook image is unknown; the volume
    # must remain writable whatever user the process adopts.
    "d /var/lib/open-notebook/data 0777 root root -"
  ];

  # ── Containers (k3s, were rootful podman) ────────────────────────────────
  # ONE pod, three containers (app + origin + SurrealDB) sharing its loopback,
  # all off the host network: 127.0.0.1:8556 -> 8503 (the `origin` nginx
  # sidecar, which fronts the UI on 8502) and 127.0.0.1:9601 -> 5055 (API) are
  # published by the portmap CNI plugin, which is exactly what
  # `podman -p 127.0.0.1:8556:8502` did (the image itself binds 8502/5055, and
  # 8502 is taken on the host by marc's own process). SurrealDB is still never
  # published anywhere: the app reaches it on the pod's loopback.
  services.k3sApps.open-notebook = {
    image = "docker.io/lfnovo/open_notebook:v1-latest";
    pull = "newer";
    hostNetwork = false;
    # The UI port is published by the `origin` sidecar below (single HTTP entry
    # point of the pod); only the API stays published straight off the app.
    ports = [
      {
        containerPort = 5055;
        hostPort = portApi;
        hostIP = "127.0.0.1";
      }
    ];
    volumes = ["/var/lib/open-notebook/data:/app/data"];
    envFiles = [config.sops.templates."open-notebook.env".path];
    # NO API_URL (it was https://notebook.marcpartensky.com until 11/12/2026).
    # The front's /config route returns it verbatim and the client browses
    # `<apiUrl>/api`, so the intra twin and the short tailnet name called the
    # PUBLIC domain in cross-origin, behind the SSO gate, and showed "Unable to
    # Connect to API Server". Without it the route auto-detects
    # `https://<host>:5055`, just as broken. The sidecar answers /config with the
    # request's own origin and the Next.js rewrite (INTERNAL_API_URL default
    # http://localhost:5055) reaches the API inside the pod: same origin on
    # every door, no CORS, no SSO hop.
    extraContainers = [
      {
        # One HTTP entry point: answers /config with the origin the browser
        # used, proxies everything else to the front. Same network namespace as
        # the app, hence 127.0.0.1:8502.
        name = "origin";
        image = "docker.io/nginxinc/nginx-unprivileged:alpine";
        # IfNotPresent (default): a 20 MB static image, no need to re-pull it at
        # every wake of a scale-to-zero pod.
        #
        # The config is embedded in the command instead of bind-mounted: a store
        # path inside the k3s manifest string is refused by Nix ("a string is
        # not allowed to refer to a store path"), and the unprivileged image
        # cannot write /etc/nginx. readFile drops the path context, so the YAML
        # carries the text only.
        entrypoint = [ "/bin/sh" "-c" ];
        cmd = [
          "printf '%s' ${lib.escapeShellArg (builtins.readFile ./nginx.conf)} > /tmp/nginx.conf && exec nginx -c /tmp/nginx.conf -g 'daemon off;'"
        ];
        ports = [
          {
            containerPort = 8503;
            hostPort = portUi;
            hostIP = "127.0.0.1";
          }
        ];
        limits.memory = "128Mi";
      }
      {
        name = "surreal";
        image = "docker.io/surrealdb/surrealdb:v2";
        pull = "newer";
        cmd = [
          "start"
          "--log"
          "info"
          "--user"
          "root"
          "--pass"
          "root"
          "rocksdb:/mydata/mydatabase.db"
        ];
        volumes = ["/var/lib/open-notebook/surreal:/mydata"];
        # The v2 image runs as a non-root uid, while /mydata is root:root (0755)
        # and already holds a root-owned rocksdb: without uid 0 surreal dies on
        # "While renaming a file to /mydata/mydatabase.db/LOG: Permission denied".
        containerSecurityContext = {
          runAsUser = 0;
          runAsGroup = 0;
        };
      }
    ];
    limits.memory = "2Gi";
    # ON DEMAND (services/sablier, kubernetes provider): a research notebook is
    # opened by bursts, so the pod is scaled to 0 between sessions instead of
    # holding the app + SurrealDB (~1 GiB) forever. The labels are what the
    # daemon watches; `auto-stop-on-startup` puts it back to 0 after a boot or a
    # daemon restart, so this module does NOT set replicas = 0 (the k3s addon
    # controller would re-apply it over a live session).
    labels = {
      "sablierapp.dev/enable" = "true";
      "sablierapp.dev/group" = "notebook";
    };
  };

  # Open Notebook -> Audiobookshelf bridge. ABS has no pull API: it's
  # therefore a timer that pushes finished episodes into the "Open Notebook" item
  # of the "Voix IA" podcast library (/srv/media/audiobooks/voix-ia).
  # Idempotent via a state file under /var/lib/hermes/.hermes/state + via the
  # list of file names already known to ABS, so a restart or a
  # state loss does not duplicate episodes.
  systemd.services.on-abs-sync = {
    description = "Publishes new Open Notebook podcasts to Audiobookshelf";
    after = [ "k3s-app-open-notebook.service" "audiobookshelf.service" ];
    serviceConfig = {
      Type = "oneshot";
      User = "hermes";
      Group = "hermes";
      ExecStart = "${absSync}/bin/on-abs-sync --library-id ${absLibraryId} --folder-id ${absFolderId} --title \"${absTitle}\"";
    };
  };

  systemd.timers.on-abs-sync = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "10min";
      Persistent = true;
    };
  };

  # Public exposure: notebook.marcpartensky.com -> the Sablier FRONT, not the
  # pod port: the pod sleeps between sessions and only a request through the
  # front wakes it (see kubernetesFrontedServices below). The healthcheck moves
  # with the target (/ping on the front, answered by Traefik before any router);
  # a probe left on the app's / would wake the pod every 30 s, forever, which is
  # exactly what the scale-to-zero removes.
  services.newt.blueprint.proxy-resources.open-notebook = {
    name = "open-notebook";
    protocol = "http";
    full-domain = "notebook.marcpartensky.com";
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

  # The Sablier door (services/sablier, kubernetes provider): the group is the
  # label above, the target is the loopback port the portmap CNI publishes
  # while the pod runs. 30 min of silence and the pod is back to 0, longer than
  # the other doors because a podcast render (LLM + TTS over many clips) runs
  # for minutes and must not be killed mid-episode.
  #
  # Both names wake it: https://notebook (tailnet, internal CA) and
  # https://notebook.intra.marcpartensky.com, because the middleware is merged
  # into the two routers modules/intra-hosts.nix already declares.
  services.sablier.kubernetesFrontedServices.notebook = {
    displayName = "Open Notebook";
    publicHost = "notebook.marcpartensky.com";
    intraName = "notebook";
    target = "http://127.0.0.1:${toString portUi}";
    sessionDuration = "30m";
  };

  # Safeguard: never a port open to the LAN, exposure = Pangolin/newt + loopback.
  assertions = [
    {
      assertion = !(lib.elem portUi config.networking.firewall.allowedTCPPorts)
               && !(lib.elem portApi config.networking.firewall.allowedTCPPorts);
      message = "open-notebook: ${toString portUi}/${toString portApi} must not be open at the firewall (loopback + Pangolin only).";
    }
  ];
}
