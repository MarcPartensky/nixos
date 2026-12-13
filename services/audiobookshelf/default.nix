{
  config,
  lib,
  pkgs,
  ...
}:

# Audiobook and podcast server. Library under /srv/media (shared ZFS
# dataset, cf. services/media: /home/marc/media is banned for
# services because systemd-tmpfiles fails there, "Detected unsafe path transition").
{
  # audiobookshelf API key (created in Settings > Users, hermes account): in
  # secrets/audiobookshelf.yml (dedicated sops file, common.yml/tower.yml are
  # not editable by hermes without the age private key). Not yet
  # consumed by a service: available for a future MCP or script.
  sops.secrets."audiobookshelf_api_key" = {
    sopsFile = ../../secrets/audiobookshelf.yml;
    owner = "hermes";
    group = "hermes";
    mode = "0400";
  };

  # The web client shipped by ABS hardcodes the /audiobookshelf base path when
  # it builds the OIDC entry point (/audiobookshelf/auth/openid?callback=<page>),
  # while this instance answers on the domain root: the callback never matched
  # global.RouterBasePath and ABS replied 400 "Invalid callback URL - must be
  # same-origin". Same origin is already enforced just above in that function,
  # so accepting any same-origin path is the minimal, honest fix.
  # --replace-fail so a bump that moves this code breaks the build instead of
  # silently reinstating the 400.
  services.audiobookshelf.package = pkgs.audiobookshelf.overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      substituteInPlace server/auth/OidcAuthStrategy.js \
        --replace-fail "if (!resolvedUrl.pathname.startsWith(global.RouterBasePath + '/')) {" \
        "if (!resolvedUrl.pathname.startsWith('/')) {"
    '';
  });

  services.audiobookshelf = {
    enable = true;
    host = "0.0.0.0";
    port = 8000;
  };

  users.users.audiobookshelf.extraGroups = [ "media" ];

  # --- Zitadel OIDC (Audiobookshelf project, client 400636689137074476) ------
  # ABS keeps its auth settings in its own SQLite (settings table, key
  # server-settings) and exposes them through PATCH /api/auth-settings: unlike
  # the other apps there is no config file to write, so Nix cannot own these
  # values. They were set through that API, in this shape:
  #   authActiveAuthMethods      ["local","openid"]   (local kept = break glass)
  #   authOpenIDIssuerURL        https://auth.marcpartensky.com
  #   authOpenIDAuthorizationURL https://auth.marcpartensky.com/oauth/v2/authorize
  #   authOpenIDTokenURL         https://auth.marcpartensky.com/oauth/v2/token
  #   authOpenIDUserInfoURL      https://auth.marcpartensky.com/oidc/v1/userinfo
  #   authOpenIDJwksURL          https://auth.marcpartensky.com/oauth/v2/keys
  #   authOpenIDLogoutURL        https://auth.marcpartensky.com/oidc/v1/end_session
  #   authOpenIDClientID         400636689137074476
  #   authOpenIDClientSecret     generated on the Zitadel app (lives in ABS only)
  #   authOpenIDSubfolderForRedirectURLs ""   (app served at the domain root)
  #   authOpenIDAutoLaunch true, AutoRegister false, MatchExistingBy "email"
  # AutoLaunch redirects straight to Zitadel; ?autoLaunch=0 on /login keeps the
  # password form reachable for the root account.
  # Secrets needed to recreate it: the client secret above, and the root account
  # email marc@marcpartensky.com set on the ABS user (MatchExistingBy links the
  # OIDC identity to the existing root account instead of creating a new one).

  systemd.tmpfiles.rules = [
    "d /srv/media/audiobooks 2775 root media -"
    "d /srv/media/podcasts 2775 root media -"
  ];

  networking.firewall.allowedTCPPorts = [ 8000 ]; # web interface, LAN only

  # Public exposure via Pangolin (newt, site "tower"): audiobookshelf.marcpartensky.com
  # -> 127.0.0.1:8000. Same scheme as jellyfin: `proxy-resources` + `protocol`
  # (this VPS's Pangolin silently ignores `public-resources`/`mode`,
  # cf. services/newt). No Pangolin auth: audiobookshelf has its own auth.
  services.newt.blueprint.proxy-resources.audiobookshelf = {
    name = "audiobookshelf";
    protocol = "http";
    full-domain = "audiobookshelf.marcpartensky.com";
    targets = [
      {
        hostname = "127.0.0.1";
        port = 8000;
        method = "http";
        healthcheck = {
          enabled = true;
          hostname = "127.0.0.1";
          port = 8000;
          path = "/healthcheck";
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
