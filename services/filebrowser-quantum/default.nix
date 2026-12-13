# services/filebrowser-quantum/default.nix
# FileBrowser QUANTUM (github.com/gtsteffaniak/filebrowser), the maintained
# fork of filebrowser/filebrowser, served on file.marcpartensky.com.
#
# Replacement of the legacy filebrowser (hurlenko/filebrowser image, old
# docker-compose in the `docker` repo, `file.marcpartensky.com` never rebuilt
# after the move to NixOS: the domain answered 404 from Pangolin on 02/12/2026,
# and the `fichier.marcpartensky.com` resource (Pangolin id 8) still pointed at
# 127.0.0.1:8080, i.e. Winnie's dev server: wrong domain, wrong target).
#
# Where things live:
#   - the CONTAINER is declared in services/quadlets/containers.nix (`filebrowser-quantum`):
#     it is applied with `just deploy filebrowser-quantum` (system scope), no
#     eval of the host conf, no generation;
#   - THIS module keeps what must stay declarative: the sops secret, the
#     config.yaml (copied into the state dir at every activation), the state
#     directory and the Pangolin route.
#
# Authentication: Zitadel OIDC (real login: the user is created/matched on
# (issuer, subject) at first login) with the app password kept as the admin
# fallback. The gate is Zitadel's projectRoleCheck on the `FileBrowser` project
# (role `user`, grant on marc), so an account without a grant cannot get in.
# Pangolin's own SSO gate stays OFF (auth.sso-enabled = false): the app already
# does OIDC, and stacking the two means two redirects for one visit.
# The app password (= `admin`) comes from secrets/filebrowser.yml (sops) through
# FILEBROWSER_ADMIN_PASSWORD, which the app reapplies at every start: a password
# changed in the UI does not survive a container restart, the sops value is the
# source of truth.
#
# Source exposed: /home/marc, mounted at /srv/home in the container (same data
# as the legacy filebrowser, which mounted /home/marc as /data). The container
# runs as uid 1000 (marc) because a rootless container owned by hermes cannot
# read /home/marc (hermes has only --x on it): the quadlet is therefore a
# SYSTEM unit, deployed as root.
{
  config,
  lib,
  pkgs,
  ...
}: let
  # Loopback port, published by the quadlet (127.0.0.1:8091 -> 80).
  port = 8091;

  # State directory: database + this config. Mounted as
  # /home/filebrowser/data, which is where the image looks for config.yaml.
  stateDir = "/var/lib/filebrowser-quantum";

  # Container user: marc, the owner of the exposed tree. GID 100 = users.
  runAs = "1000:100";

  configFile = pkgs.writeText "filebrowser-quantum.yaml" ''
    http:
      # Internal port of the image. NOT 80: the container runs as uid 1000
      # (--user 1000:100, needed to read /home/marc) and a non-root process
      # cannot bind a privileged port ("bind: permission denied"). The quadlet
      # publishes 127.0.0.1:8091 -> 8080.
      port: 8080
      # Pangolin/gerbil terminates TLS: without this the app sees http,
      # scopes cookies to the wrong scheme and logs the proxy IP for everyone.
      trustProxyHeaders: true
      # gerbil/newt reaches the app from the host loopback. Required by v2.1:
      # with trustProxyHeaders alone the X-Forwarded-For is IGNORED (warned at
      # startup) and every client IP collapses to the proxy address.
      trustedProxies:
        - 127.0.0.1/32
        - ::1/128

    server:
      sources:
        - path: /srv/home
          name: Home
          config:
            # Granted to every user created later (only `admin` exists today).
            defaultEnabled: true

    auth:
      # No adminPassword here: it comes from FILEBROWSER_ADMIN_PASSWORD
      # (sops), so the secret never enters the nix store.
      methods:
        password:
          # v2.1 moved adminUsername under methods.password (the old
          # auth.adminUsername is deprecated and logged as a warning).
          adminUsername: admin
          enabled: true
          minLength: 10
          signup: false
        # Real Zitadel OIDC: the user logs in with his own identity, the app
        # creates/matches the local user on (issuer, subject). The password
        # method stays enabled as the admin fallback (a lost IdP must not lock
        # the file manager). The gate is Zitadel's: the app lives in the
        # `FileBrowser` project with projectRoleCheck, so only an account
        # holding a grant on that project can complete the login.
        oidc:
          enabled: true
          # Public value (not a secret); the clientSecret arrives through
          # FILEBROWSER_OIDC_CLIENT_SECRET (sops template).
          clientId: "402146426731168044"
          issuerUrl: "https://auth.marcpartensky.com"
          # offline_access: the app gets a refresh token, so its session
          # renews without bouncing the user through the login page.
          scopes: "openid email profile offline_access"
          # Zitadel's preferred_username is the e-mail here: key the local user
          # on a stable, human-readable identifier.
          userIdentifier: "email"

    frontend:
      name: Files
  '';
in {
  # Dotenv read by the quadlet (EnvironmentFile=/run/secrets/rendered/filebrowser.env).
  # The value is a long random string generated on 02/12/2026 and also kept for
  # marc in /var/lib/hermes/filebrowser-admin-password.txt (0400, hermes).
  sops.secrets."filebrowser_admin_password" = {
    sopsFile = ../../secrets/filebrowser.yml;
  };
  # Zitadel OIDC client secret (app "FileBrowser", project 402146425909018924).
  # Kept in the same sops file as the admin password: both are re-provisioned by
  # the same activation.
  sops.secrets."filebrowser_oidc_client_secret" = {
    sopsFile = ../../secrets/filebrowser.yml;
  };
  sops.templates."filebrowser.env" = {
    content = ''
      FILEBROWSER_ADMIN_PASSWORD=${config.sops.placeholder."filebrowser_admin_password"}
      FILEBROWSER_OIDC_CLIENT_SECRET=${config.sops.placeholder."filebrowser_oidc_client_secret"}
    '';
    owner = "root";
    mode = "0400";
  };

  # State dir owned by the container user.
  # NOTE: systemd 260 refuses the `uid:gid` form ("Failed to resolve user
  # '1000:100': Unknown user") -- user and group must be two separate fields,
  # otherwise systemd-tmpfiles silently skips the whole rule and the quadlet
  # dies on "statfs /var/lib/filebrowser-quantum: no such file or directory".
  systemd.tmpfiles.rules = ["d ${stateDir} 0750 1000 100 - -"];

  # config.yaml is INSTALLED by a oneshot rather than copied by tmpfiles: a
  # store path carries mtime 1970, so `C+` never replaces the destination
  # ("source not newer") and the app silently kept an obsolete config. install
  # writes unconditionally. The unit is restarted by any rebuild that changes
  # the config (its ExecStart changes), and the container has Restart=always.
  systemd.services."filebrowser-quantum-config" = {
    description = "Install the FileBrowser Quantum config.yaml (nix store -> state dir)";
    wantedBy = ["multi-user.target"];
    before = ["k3s-app-filebrowser-quantum.service"];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.coreutils}/bin/install -m 0644 -o 1000 -g 100 ${configFile} ${stateDir}/config.yaml";
    };
  };

  # k3s pod (was the system quadlet of services/quadlets/containers.nix).
  # hostNetwork = false + hostPort 8091 -> 8080: podman published exactly that,
  # and the app keeps binding 8080 as uid 1000 (a non-root process cannot bind
  # a privileged port anyway).
  services.k3sApps.filebrowser-quantum = {
    image = "docker.io/gtstef/filebrowser:stable";
    pull = "newer";
    hostNetwork = false;
    ports = [
      {
        containerPort = 8080;
        hostPort = port;
        hostIP = "127.0.0.1";
      }
    ];
    volumes = [
      "/home/marc:/srv/home"
      "${stateDir}:/home/filebrowser/data"
    ];
    envFiles = ["/run/secrets/rendered/filebrowser.env"];
    # marc reads /home/marc, and the state dir is already 1000:100.
    podSecurityContext = {
      runAsUser = 1000;
      runAsGroup = 100;
    };
    containerSecurityContext.allowPrivilegeEscalation = false;
    # config.yaml lives in the state dir: a changed config must restart the pod,
    # and the store path in the manifest is what does it.
    annotations."config-hash" = builtins.hashString "sha256" (toString configFile);
    limits.memory = "512Mi";
    # ON DEMAND (services/sablier, kubernetes provider): a file manager is
    # opened in bursts, so the pod is scaled to 0 between sessions instead of
    # holding ~120 MB forever. The labels are what the daemon watches;
    # `auto-stop-on-startup` puts it back to 0 after a boot or a daemon
    # restart, so this module does NOT need replicas = 0 (which the k3s addon
    # controller would re-apply over a live session).
    labels = {
      "sablierapp.dev/enable" = "true";
      "sablierapp.dev/group" = "filebrowser";
    };
  };

  # Public exposure: file.marcpartensky.com -> the Sablier FRONT (9080), not
  # the pod port: the pod sleeps between sessions and only a request through
  # the front wakes it (see kubernetesFrontedServices below). The healthcheck
  # moves with the target (/ping on the front, answered by Traefik before any
  # router); a probe left on /health of the app would wake the pod every 30 s,
  # forever, which is exactly what the scale-to-zero removes.
  services.newt.blueprint.proxy-resources.filebrowser = {
    name = "filebrowser";
    protocol = "http";
    full-domain = "file.marcpartensky.com";
    auth.sso-enabled = false;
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
  # while the pod runs. 15 min of silence and the pod is back to 0, like
  # termix/cage; a session that gets dropped while browsing costs one wake
  # (~10 s, the image is local).
  #
  # Both names wake it: https://file (tailnet, internal CA) and
  # https://file.intra.marcpartensky.com, because the middleware is merged into
  # the two routers modules/intra-hosts.nix already declares.
  services.sablier.kubernetesFrontedServices.filebrowser = {
    displayName = "Files";
    publicHost = "file.marcpartensky.com";
    intraName = "file";
    target = "http://127.0.0.1:${toString port}";
    sessionDuration = "15m";
  };
}
