# Homarr: no nixpkgs package, so a declarative k3s workload.
# Configured only in its UI (SQLite in /var/lib/homarr).
#
# ON DEMAND since 09/12/2026: the dashboard is opened in bursts, so the pod is
# scaled to 0 between sessions instead of holding ~280 MB forever. The domain
# goes through the Sablier front (kubernetesFrontedServices below), never
# straight to the pod port: only a request through the front wakes it.
# Consequence to keep in mind: Homarr's own integration checks (docker, ping,
# widget refreshes) only run while the pod runs.
{
  lib,
  pkgs,
  ...
}: let
  domain = "homarr.marcpartensky.com";
  # Container port 7575, published on this loopback port by the portmap CNI
  # plugin (`ss -ltn` shows nothing: it is an iptables rule, not a listener).
  port = 7615;
in {
  systemd.tmpfiles.rules = [
    "d /var/lib/homarr 0770 1000 1000 -"
  ];

  # Homarr requires an encryption key; generated only once outside the
  # flake (no plaintext secret in git).
  systemd.services.homarr-secret = {
    description = "Homarr encryption key (generated once)";
    wantedBy = [ "multi-user.target" ];
    before = [ "podman-homarr.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      if [ ! -s /var/lib/homarr/secret.env ]; then
        echo "SECRET_ENCRYPTION_KEY=$(${pkgs.openssl}/bin/openssl rand -hex 32)" > /var/lib/homarr/secret.env
        chmod 0600 /var/lib/homarr/secret.env
      fi
    '';
  };

  # k3s: the image binds 7575, published on 127.0.0.1:7615 by the portmap CNI
  # plugin (podman did `-p 127.0.0.1:7615:7575`). hostNetwork = false keeps the
  # container off the host network.
  #
  # The two labels are what the Sablier kubernetes provider watches; the group
  # is `homarr`. No `replicas = 0` here on purpose: the k3s addon controller
  # would re-apply it over a live session.
  services.k3sApps.homarr = {
    image = "ghcr.io/homarr-labs/homarr:latest";
    pull = "newer";
    hostNetwork = false;
    ports = [
      {
        containerPort = 7575;
        hostPort = port;
        hostIP = "127.0.0.1";
      }
    ];
    volumes = ["/var/lib/homarr:/appdata"];
    # The key is generated on the host, outside the flake (no plaintext secret
    # in git): the module turns the file into a Secret at activation.
    envFiles = ["/var/lib/homarr/secret.env"];
    env.TZ = "America/New_York";
    after = ["homarr-secret.service"];
    limits.memory = "1Gi";
    labels = {
      "sablierapp.dev/enable" = "true";
      "sablierapp.dev/group" = "homarr";
    };
  };

  systemd.services."k3s-app-homarr".requires = ["homarr-secret.service"];

  # The Sablier door (services/sablier, kubernetes provider): the group is the
  # label above, the target is the loopback port the portmap CNI publishes while
  # the pod runs. 15 min of silence and the pod is back to 0, like
  # termix/filebrowser; a session dropped mid-browse costs one wake (~10 s, the
  # image is local).
  #
  # Both names wake it, https://homarr (tailnet, internal CA) and
  # https://homarr.intra.marcpartensky.com, because the middleware is merged
  # into the two routers modules/intra-hosts.nix already declares for `homarr`.
  # The nginx vhost on 8675 that used to front this pod is gone: the proxy now
  # goes straight to the published port.
  services.sablier.kubernetesFrontedServices.homarr = {
    displayName = "Homarr";
    publicHost = domain;
    intraName = "homarr";
    target = "http://127.0.0.1:${toString port}";
    sessionDuration = "15m";
  };
}
