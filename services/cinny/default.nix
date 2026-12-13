# services/cinny: Cinny, the Matrix client of the superapp.
#
# Chain: Pangolin (chat.marcpartensky.com, public, NO SSO) -> newt (site tower)
#        -> 127.0.0.1:8094 (nginx, static bundle). Tailnet: `https://chat` and
#        `https://chat.intra.marcpartensky.com` (modules/intra-hosts.nix).
#
# Why sso-enabled = false, unlike the other apps: a chat client has to be able
# to show its OWN login form, and Pangolin's login page cannot render inside
# capi's iframe (it is cross-origin by construction). The bundle holds no data
# of its own: every room lives on matrix.marcpartensky.com, behind the Matrix
# password, and message bodies are E2EE in the browser. The domain therefore
# exposes a login screen, exactly like matrix.org's own client hosting.
#
# Same reasoning as ucpa-app: no repository of app code is deployed here, only
# an upstream artifact. Bumping the client = the two lines below (version and
# hash); the bundle is fetched, never compiled, so tower builds nothing.
#
# Bump recipe (verified):
#   curl -sL -o /tmp/cinny.tar.gz \
#     https://github.com/cinnyapp/cinny/releases/download/v<X.Y.Z>/cinny-v<X.Y.Z>.tar.gz
#   nix hash convert --hash-algo sha256 --to sri "$(sha256sum /tmp/cinny.tar.gz | cut -d' ' -f1)"
{ config, lib, pkgs, ... }:
let
  cfg = config.services.cinny;

  port = 8094;
  domain = "chat.marcpartensky.com";
  version = "5.0.1";

  # Upstream release artifact: dist/ already built (the repo needs node + vite,
  # the release does not). fetchurl = fixed-output derivation, checked against
  # the hash below on every build.
  tarball = pkgs.fetchurl {
    url = "https://github.com/cinnyapp/cinny/releases/download/v${version}/cinny-v${version}.tar.gz";
    hash = "sha256-+2nZOuEXke2hhXv7mp+Vxui94bLHwH+aSO2a988GHyU=";
  };

  dist = pkgs.runCommandLocal "cinny-${version}" { } ''
    mkdir -p $out
    tar xzf ${tarball} -C $out --strip-components=1
    # Source maps are ~6 MB that a browser only ever fetches from devtools.
    find $out -name '*.map' -delete
    # `defaultHomeserver` points at the local Synapse, so the login page opens on
    # the right server and a user never types a homeserver URL.
    install -m 0644 ${./config.json} $out/config.json
  '';
in
{
  options.services.cinny = {
    enable = lib.mkEnableOption "Cinny, Matrix web client (chat.marcpartensky.com)";
  };

  config = lib.mkIf cfg.enable {
    services.nginx.virtualHosts.${domain} = {
      listen = [
        {
          addr = "127.0.0.1";
          port = port;
        }
      ];
      serverName = domain;
      root = dist;

      # The app is a single-page shell: anything unknown goes back to index.html,
      # but a missing /assets/* file must 404 (a 200 HTML answer to a .wasm
      # request fails silently in the browser).
      locations."/" = {
        tryFiles = "$uri $uri/ /index.html";
      };

      # hashed bundles: immutable, one year. Everything else: revalidate, or a
      # client keeps a stale config.json / index.html / service worker.
      locations."/assets/" = {
        extraConfig = ''
          add_header Cache-Control "public, max-age=31536000, immutable";
        '';
      };
      locations."= /index.html" = {
        extraConfig = ''
          add_header Cache-Control "no-store";
        '';
      };
      locations."= /config.json" = {
        extraConfig = ''
          add_header Cache-Control "no-store";
        '';
      };
      locations."= /sw.js" = {
        extraConfig = ''
          add_header Cache-Control "no-store";
        '';
      };
      locations."= /manifest.json" = {
        extraConfig = ''
          add_header Cache-Control "no-store";
        '';
      };

      extraConfig = ''
        index index.html;
        # No `types { }` block here on purpose: a types block at server level
        # REPLACES the mime.types mapping instead of adding to it, and every
        # file (index.html, .js, .wasm) then answers application/octet-stream,
        # which the WebView downloads instead of rendering. nginx 1.30 already
        # maps application/wasm (conf/mime.types).
      '';
    };

    # Public door: the blueprint is the source of truth, newt re-applies it on
    # every start (an API `sso: false` alone would be reverted).
    services.newt.blueprint.proxy-resources.chat = {
      name = "chat";
      protocol = "http";
      full-domain = domain;
      # See the header: the Matrix login is the auth, not the Pangolin dashboard.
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
            path = "/";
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
        assertion = !(lib.elem port config.networking.firewall.allowedTCPPorts);
        message = "cinny: port ${toString port} must not be open in the firewall (tailnet access + Pangolin only).";
      }
    ];
  };
}
