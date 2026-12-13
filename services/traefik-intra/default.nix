{ config, lib, ... }:
# INTERNAL TLS proxy of the tailnet, on tower.
#
# Two sets of names for the same backend:
#   - `<service>.intra.marcpartensky.com`: public Let's Encrypt certificate
#     (wildcard DNS-01), so valid even on a device that does not have the internal
#     root installed (borrowed phone, TV, a friend's machine).
#   - `<service>` short: certificate signed by the internal CA (step), valid
#     only where the root is installed, but tiny URL.
#
# Port 9443: 443 is the Tor relay (services/tor, ORPort 443) and 8443 is
# KasmVNC. Firewall: only trusted interfaces (tailscale0, ygg) reach
# this port, the LAN and internet do not see it.
let
  domain = "intra.marcpartensky.com";

  # Short names -> backend, single source in modules/intra-hosts.nix. Adding
  # an entry there is enough: the router, the certificate signed by the internal CA,
  # the hosts entry and the DNS rewrite are generated.
  local = import ../../modules/intra-hosts.nix;
  names = builtins.attrNames local;

  # Short PUBLIC names for the same backends: `jf.marcpartensky.com` instead
  # of `jellyfin.intra.marcpartensky.com`. The certificate is Let's Encrypt
  # (DNS-01), so accepted by any device without installing a private root:
  # it is the only way for native clients (Jellyfin Android app, TV).
  # The list lives in modules/public-hosts.nix, shared with the DNS rewrites
  # of the AdGuard instances: resolution stays internal to the tailnet, no
  # public record points to the mesh IP.
  public = import ../../modules/public-hosts.nix;

  tlsDomain = {
    certResolver = "le-dns";
    # Without `domains`, Traefik would request one certificate per hostname; here
    # the wildcard is requested ONCE, reused by all routers.
    domains = [ { main = domain; sans = [ "*.${domain}" ]; } ];
  };
in
{
  imports = [ ../../modules/nixos/intra-ca ];

  # Invariant: each value of modules/public-hosts.nix must be a KEY of
  # modules/intra-hosts.nix (it names the backend service the public router
  # points at). A stale value does not break the eval: Traefik just DISABLES
  # the router (`the service "aonsoku@file" does not exist`), so the public name
  # silently stops answering from the tailnet. Fail at eval instead.
  assertions = [
    {
      assertion = lib.all (v: lib.hasAttr v local) (lib.attrValues public);
      message = ''
        modules/public-hosts.nix points at a name absent from modules/intra-hosts.nix
        (the value must be one of: ${lib.concatStringsSep ", " (lib.attrNames local)})
      '';
    }
  ];

  services.intraCa = {
    enable = true;
    inherit names;
  };

  services.traefik = {
    enable = true;
    # CF_DNS_API_TOKEN, rendered by sops at startup (never in the store).
    environmentFiles = [ config.sops.templates."traefik-dns.env".path ];

    staticConfigOptions = {
      entryPoints.websecure.address = ":9443";
      # Dashboard served by the `api@internal` service through the router
      # below (tailnet only). `api.insecure` stays OFF on purpose: it would
      # listen on 0.0.0.0:8080, a port already taken on tower by the winnie
      # dev proxy, and would expose the API to the LAN.
      api.dashboard = true;
      certificatesResolvers.le-dns.acme = {
        email = "marc.partensky@proton.me";
        storage = "/var/lib/traefik/acme.json";
        dnsChallenge = {
          provider = "cloudflare";
          resolvers = [ "1.1.1.1:53" "9.9.9.9:53" ];
        };
      };
    };

    dynamicConfigOptions = {
      http = {
        routers =
          # Short name: internal CA certificate, selected by SNI.
          (lib.mapAttrs' (name: _: lib.nameValuePair "${name}-local" ({
            rule = "Host(`${name}`)";
            entryPoints = [ "websecure" ];
            service = name;
            tls = { };
          } // lib.optionalAttrs (name == "voice") {
            # The voice gateway has no login of its own once the mesh is the
            # gate: the proxy marks the request and the gateway trusts it
            # (pairing a device token per browser was the alternative).
            middlewares = [ "voice-trust" ];
          })) local)
          //
          (lib.mapAttrs' (name: _: lib.nameValuePair "${name}-intra" ({
            rule = "Host(`${name}.${domain}`)";
            entryPoints = [ "websecure" ];
            service = name;
            tls = tlsDomain;
          } // lib.optionalAttrs (name == "voice") {
            middlewares = [ "voice-trust" ];
          })) local)
          //
          (lib.mapAttrs' (host: name: lib.nameValuePair "${name}-public" {
            rule = "Host(`${host}`)";
            entryPoints = [ "websecure" ];
            service = name;
            # One certificate per public name (no wildcard here: the Cloudflare
            # A record is a precise name, and the wildcard *.marcpartensky.com
            # belongs to the VPS).
            tls = {
              certResolver = "le-dns";
              domains = [ { main = host; } ];
            };
          }) public)
          //
          # Dashboard of THIS proxy (the intranet one), reachable from the
          # tailnet only: the router points the `api@internal` service, which
          # serves the dashboard under /dashboard/. No DNS-01 per name: the
          # wildcard *.intra.marcpartensky.com already in acme.json covers
          # traefik.intra.marcpartensky.com, which AdGuard resolves to the
          # mesh IP like the other *.intra names.
          {
            traefik-dashboard = {
              rule = "Host(`traefik.${domain}`)";
              entryPoints = [ "websecure" ];
              service = "api@internal";
              tls = tlsDomain;
            };
          }
          //
          # Pangolin's HTTP surface is split in 1.21.1: the dashboard Web UI
          # listens on 3002, the dashboard API (and the newt endpoints:
          # /api/v1/auth/newt, /api/v1/versions, /api/v1/ws) on 3007. The public
          # edge learns that split from Pangolin itself (Traefik HTTP provider on
          # :3008), but this proxy only knows the `pangolin` backend (3002): a
          # request to /api/v1/* on the mesh twin fell into the Next.js 404 page.
          # That is what broke the WHOLE public edge on 12/12: newt runs on tower,
          # resolves pangolin.vps.marcpartensky.com to this proxy, failed to get
          # its token (404) and retried forever -> site offline, every Pangolin
          # resource down. Mirror the split here. The rule is longer than the
          # generated Host-only router, so Traefik gives this one priority.
          {
            pangolin-vps-api = {
              rule = "Host(`pangolin.vps.marcpartensky.com`) && PathPrefix(`/api`)";
              entryPoints = [ "websecure" ];
              service = "pangolin-api";
              tls = {
                certResolver = "le-dns";
                domains = [ { main = "pangolin.vps.marcpartensky.com"; } ];
              };
            };
          };

        services = lib.mapAttrs (name: url: {
          loadBalancer.servers = [ { url = url; } ];
        }) local
        // {
          # Dashboard API of the VPS dashboard (see the router above). The VPS
          # listens on the mesh address, so the current flows through the tailnet.
          pangolin-api.loadBalancer.servers = [ { url = "http://100.64.0.1:3007"; } ];
        };

        middlewares = {
          # Marks a request that came through this proxy (tailnet only) so the
          # voice gateway can skip its device-token pairing. customRequestHeaders
          # OVERWRITES any client-supplied value, so the marker cannot be forged
          # from outside the proxy.
          voice-trust = {
            headers.customRequestHeaders = {
              "X-Gateway-Trust" = "intra";
            };
          };
        };
      };

      # Certificates are declared at the ROOT of the dynamic file, not under
      # `http`: otherwise Traefik rejects the config ("field not found, node: tls").
      # Leaf files written by intra-ca-issue (systemd, before traefik).
      tls.certificates = map (name: {
        certFile = "/var/lib/traefik-certs/${name}.crt";
        keyFile = "/var/lib/traefik-certs/${name}.key";
      }) names;
    };
  };

  # Tor holds 0.0.0.0:443 on tower (ORPort). A REDIRECT in PREROUTING limited
  # to the mesh IP alone sends the tailnet's 443 to entrypoint 9443:
  # `https://mesh` works without a port, and the Tor relay is not touched. The
  # packets concerned arrive via tailscale0, so the LAN and internet are
  # not affected.
  networking.firewall.extraCommands = ''
    iptables -t nat -C PREROUTING -d 100.64.0.3 -p tcp --dport 443 -j REDIRECT --to-ports 9443 2>/dev/null || \
    iptables -t nat -A PREROUTING -d 100.64.0.3 -p tcp --dport 443 -j REDIRECT --to-ports 9443
    # Traffic emitted BY tower to its own mesh IP goes out via OUTPUT: it does not
    # pass through PREROUTING and thus hit the Tor relay (0.0.0.0:443).
    # Without this rule, `https://jellyfin` fails in tower's browser
    # while it works from the other nodes.
    iptables -t nat -C OUTPUT -d 100.64.0.3 -p tcp --dport 443 -j REDIRECT --to-ports 9443 2>/dev/null || \
    iptables -t nat -A OUTPUT -d 100.64.0.3 -p tcp --dport 443 -j REDIRECT --to-ports 9443
  '';

  # Cloudflare token (Zone:DNS:Edit on marcpartensky.com), encrypted for tower
  # only. Deliberately ABSENT from anywhere.yml, which tower cannot
  # decrypt.
  sops.secrets."traefik/cloudflare_dns" = {
    sopsFile = ../../secrets/traefik.yml;
    key = "cloudflare_dns_token";
    mode = "0400";
  };

  sops.templates."traefik-dns.env" = {
    mode = "0400";
    content = ''CF_DNS_API_TOKEN=${config.sops.placeholder."traefik/cloudflare_dns"}'';
  };
}
