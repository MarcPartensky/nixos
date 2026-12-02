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
          scopes: "openid email profile"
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
    before = ["filebrowser-quantum.service"];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.coreutils}/bin/install -m 0644 -o 1000 -g 100 ${configFile} ${stateDir}/config.yaml";
    };
  };

  # Public exposure: file.marcpartensky.com -> 127.0.0.1:8091, password login
  # in the app (SSO off, cf. header). The healthcheck hits /health, the only
  # unauthenticated route of the app (used by Pangolin to flag the target).
  services.newt.blueprint.proxy-resources.filebrowser = {
    name = "filebrowser";
    protocol = "http";
    full-domain = "file.marcpartensky.com";
    auth.sso-enabled = false;
    targets = [
      {
        hostname = "127.0.0.1";
        port = port;
        method = "http";
        healthcheck = {
          enabled = true;
          hostname = "127.0.0.1";
          port = port;
          path = "/health";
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
}
