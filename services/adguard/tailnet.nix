# DNS policy shared by the AdGuard instances that serve the tailnet.
#
# Both instances are advertised to every node by headscale, and tailscaled
# queries them in parallel, keeping the first answer. They must therefore
# expose the SAME blocklists and the SAME static rewrites: otherwise whether a
# domain is blocked depends on which instance happens to answer first.
#
# Only per-host settings (bindHosts) stay in the host profiles.
{ lib, ... }:
let
  # Host names shared with headscale (modules/mesh-hosts.nix).
  meshHosts = import ../../modules/mesh-hosts.nix;
  # Mesh address of the internal TLS proxy (tower).
  intraProxy = "100.64.0.3";
  rewrite = domain: ip: {
    inherit domain;
    answer = ip;
    enabled = true;
  };
in
{
  services.dnsFilter.filters = [
    {
      name = "AdGuard DNS filter";
      url = "https://adguardteam.github.io/AdGuardSDNSFilter/Filters/filter.txt";
    }
    {
      name = "HaGeZi Pro";
      url = "https://raw.githubusercontent.com/hagezi/dns-blocklists/main/adblock/pro.txt";
    }
    {
      name = "HaGeZi TIF medium";
      url = "https://raw.githubusercontent.com/hagezi/dns-blocklists/main/adblock/tif.medium.txt";
    }
    {
      name = "HaGeZi Fake";
      url = "https://raw.githubusercontent.com/hagezi/dns-blocklists/main/adblock/fake.txt";
    }
  ];

  # AdGuard answers the tailnet names itself, in addition to filtering. MagicDNS
  # normally answers them first (the query never reaches AdGuard), but a client
  # with a manual resolver (macOS networksetup) or any process that bypasses the
  # tailscaled stub asks AdGuard directly and must get the same answer.
  #
  # `enabled = true` is NOT optional: without it AdGuard writes the rewrite but
  # keeps it disabled, and the name only resolves where a /etc/hosts entry
  # exists. With two resolvers racing, that is worse than no rewrite at all:
  # the instance without the name returns NXDOMAIN and can win the race.
  services.dnsFilter.extraRewrites =
    # Short names of the internal TLS proxy (services/traefik-intra on tower).
    # Read from the same list that declares the routers, so a new name can
    # never resolve on one resolver and not on the other.
    lib.mapAttrsToList (name: _: rewrite name intraProxy)
      (import ../../modules/intra-hosts.nix)
    # Public names of the same proxy: they carry a Let's Encrypt certificate
    # (accepted everywhere) but are still resolved only here, inside the
    # tailnet. No public DNS record points to the mesh address.
    #
    # EXCEPTION: `pangolin.vps.marcpartensky.com` is deliberately NOT rewritten.
    # It is the WireGuard endpoint that Pangolin hands to the newt site running
    # on tower (gerbil.base_endpoint). Answered with the mesh address, newt
    # sent its handshake to tower itself (100.64.0.3:51820), gerbil's wg0
    # never got a handshake and every proxied resource of this site answered
    # 504/timeout at the edge while the local apps were healthy (12/12/2026).
    # A site must reach its server at a public address; the dashboard keeps its
    # mesh twins (`pangolin`, `pangolin.intra.marcpartensky.com`).
    ++ lib.mapAttrsToList (host: _: rewrite host intraProxy)
      (removeAttrs (import ../../modules/public-hosts.nix) [ "pangolin.vps.marcpartensky.com" ])
    ++ lib.concatMap (h: [
      (rewrite h.name h.ip)
      (rewrite "${h.name}.marcpartensky.com" h.ip)
    ]) meshHosts;
}
