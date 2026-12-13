# services/bookshelf/default.nix
# Bookshelf (github.com/pennydreadful/bookshelf), the maintained revival of
# Readarr, on books.marcpartensky.com.
#
# WHY IT REPLACES services/readarr: the Servarr team retired Readarr in June
# 2025 and its metadata service with it, so the nixpkgs module (0.4.18) could no
# longer add a book. Bookshelf is the same codebase with a working metadata
# source, and it keeps the Readarr config layout, so it takes over
# /home/marc/readarr as-is. Tag `softcover` = Goodreads metadata, the
# backward-compatible one (the `hardcover` tag has better metadata but needs a
# fresh database and a yearly API token).
#
# METADATA: the shared rreading-glasses instance shipped by default in the image
# (https://api.bookinfo.pro), pinned explicitly here so the choice is visible.
#
# I TRIED SELF-HOSTING IT AND MEASURED WHY NOT: rreading-glasses was run as a
# sidecar (blampe/rreading-glasses + database `glasses` in the local Postgres).
# Browsing worked (/search answered), but every author/book DETAIL page failed
# from tower: `resolving author: parsing response: EOF` and
# `Post \"https://<goodreads appsync>/graphql\": HTTP 403: Forbidden`, while
# Goodreads answers tower with a 202 challenge instead of the HTML page. The same
# author id resolves fine on api.bookinfo.pro (200, {\"Name\":\"Mark Pincus\"}), so
# it is tower's egress that Goodreads deflects, not the software. Re-enabling
# self-hosting therefore needs either the `hardcover` upstream (yearly API token)
# or a non-blocked egress, not just a container.
#
# NETWORK: hostNetwork = true, because the app has to reach the host's loopback
# listeners: Prowlarr (8087) for indexers and qBittorrent (8084) as download
# client. It therefore binds 8088 on 127.0.0.1 itself, which is also the Sablier
# target and the intra-host name. 8088 and not the image default 8787: that port
# is taken by winnie-backend on tower, and 8788 by another service. It is also
# the port this app's own config.xml has carried since the nixpkgs readarr
# module. The port must stay out of the firewall: exposure is Pangolin/newt
# only, and the assertion at the bottom enforces it.
#
# ON DEMAND (Sablier, kubernetes provider, group `books`): the pod is scaled to
# 0 after 30 min of silence instead of holding ~250 MB forever. The price, said
# out loud because it is real: Bookshelf's scheduler (RSS sync, indexer
# searches, imports of finished downloads) runs INSIDE the process, so nothing
# is grabbed while the door is closed. If marc wants unattended grabbing, drop
# the two `sablierapp.dev/*` labels and `wake = false` on the fronted service:
# the pod then stays at 1 replica and the domain stays up.
{ config, lib, pkgs, ... }:
let
  port = 8088; # Bookshelf HTTP, the port its config.xml already holds

  # State of the retired nixpkgs readarr module: configuration + SQLite
  # libraries. Owned by marc (0700), which is why the pod runs as PUID/PGID
  # instead of the image's default abc.
  configDir = "/home/marc/readarr";

  # services/media: root:media 2775 setgid, so imports must land with
  # group writability (UMASK 002, PGID = media) or the rest of the stack
  # cannot rename/touch them.
  libraryDir = "/srv/media/books";
  downloadsDir = "/srv/media/downloads";
  mediaGid = 967; # group `media` on tower (getent group media)
in {
  # ── the pod ──────────────────────────────────────────────────────────────
  services.k3sApps.bookshelf = {
    image = "ghcr.io/pennydreadful/bookshelf:softcover";
    pull = "newer";
    hostNetwork = true;
    ports = [{containerPort = port;}];
    volumes = [
      "${configDir}:/config"
      "${libraryDir}:/books"
      "${downloadsDir}:/downloads"
    ];
    env = {
      TZ = "America/New_York";
      # marc (1000) + the `media` group: /config stays his, imports stay
      # writable for Jellyfin/the download clients.
      PUID = "1000";
      PGID = toString mediaGid;
      UMASK = "002";
      # config.xml still carries the old bindaddress (*); env wins over the
      # config file in the Servarr apps, and a loopback bind is what the
      # firewall assertion below assumes.
      READARR__SERVER__PORT = toString port;
      READARR__SERVER__BINDADDRESS = "127.0.0.1";
      # ONE login: Pangolin/Zitadel gates the domain, the app must not ask
      # again. External = take the identity from the proxy (same setting as
      # radarr/sonarr, see skill nixos-media-stack, pitfall 10).
      READARR__AUTH__METHOD = "External";
      # The image default, pinned: see the METADATA note in the header.
      METADATA_URL = "https://api.bookinfo.pro";
    };
    limits.memory = "1Gi";
    # Sablier reports the group ready from the ready replicas, so this probe is
    # what makes the first request of a wake land on a serving app instead of a
    # 502 during the .NET boot. /ping is the Servarr health endpoint; the
    # kubelet performs the GET itself (no curl in the image) and `host` is
    # mandatory because the app binds the host loopback, not the pod IP.
    readinessHttpGet = {
      path = "/ping";
      port = port;
      host = "127.0.0.1";
      scheme = "HTTP";
    };
    labels = {
      "sablierapp.dev/enable" = "true";
      "sablierapp.dev/group" = "books";
    };
  };

  # Public exposure: books.marcpartensky.com -> the Sablier FRONT (9080), not
  # the pod port: the pod sleeps between sessions and only a request through
  # the front wakes it. Healthcheck on the front's /ping (answered by Traefik
  # before any router), otherwise the resource is marked unhealthy and Traefik
  # answers 503.
  services.newt.blueprint.proxy-resources.books = {
    name = "books";
    protocol = "http";
    full-domain = "books.marcpartensky.com";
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

  # The Sablier door: group = the label above, target = the loopback port the
  # app binds while the pod runs. 30 min of silence, like notebook: adding an
  # author and importing a few books is a session, not a click.
  services.sablier.kubernetesFrontedServices.books = {
    displayName = "Books";
    publicHost = "books.marcpartensky.com";
    intraName = "books";
    target = "http://127.0.0.1:${toString port}";
    sessionDuration = "30m";
  };

  # Never a listener the LAN can reach: exposure is Pangolin/newt + loopback.
  assertions = [
    {
      assertion = !(lib.elem port config.networking.firewall.allowedTCPPorts);
      message = "bookshelf: ${toString port} must not be open at the firewall (loopback + Pangolin only).";
    }
  ];
}
