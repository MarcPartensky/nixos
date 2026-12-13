# services/miam/default.nix
#
# Miam: a small Animal-Crossing-ish Williamsburg you walk through with friends.
# The whole town is real OpenStreetMap data (2 994 buildings, the actual
# streets and the actual restaurants with their addresses); the server is a
# Rust/axum binary serving the front and the WebSocket rooms.
#
# Deployment: k3s pod behind a Sablier door, like bookshelf/filebrowser. A game
# is opened by a handful of people for an evening, so a pod that sleeps between
# sessions is the right shape: the Sablier front wakes it, 15 min of silence
# sends it back to 0, and the RAM comes back to tower.
#
# The image lives in the project repo (/var/lib/hermes/workspace/miam,
# `nix build .#image`) because k3s has no registry here: it is imported once
# into containerd with `k3s ctr images import`. That import is the one
# privileged gesture; after it the manifest below is the source of truth and a
# `nixos-rebuild switch` is enough.
{ config, lib, pkgs, ... }:
let
  # Loopback port the portmap CNI publishes while the pod runs: the tailnet
  # name `https://miam` (modules/intra-hosts.nix) and the Sablier target below
  # both point here, so nothing changes on the client side when the pod
  # replaces the old user unit.
  port = 9181;

  # Inside the pod the container binds 0.0.0.0:8080 (a loopback bind would be
  # unreachable through the CNI); the image already carries MIAM_BIND.
  containerPort = 8080;
in
{
  services.k3sApps.miam = {
    # Tag imported into containerd, hence the unprefixed name: with a registry
    # prefix k3s would try a remote pull and land in ErrImagePull.
    image = "miam:0.1.0";
    pull = "missing";
    hostNetwork = false;
    ports = [
      {
        inherit containerPort;
        hostPort = port;
        hostIP = "127.0.0.1";
      }
    ];
    # The server has no state on disk: the room registry is in memory, and a
    # player who reconnects rejoins its room (`?auto=1` or the gate). world.json
    # ships inside the image.
    readinessHttpGet = {
      path = "/healthz";
      port = containerPort;
    };
    # Room snapshots at 8 Hz for a handful of players: 256 MiB is two orders of
    # magnitude above the measured regime, and a limit that is too tight is what
    # turns a slow first frame into an OOMKill loop.
    limits.memory = "256Mi";
    # ON DEMAND (services/sablier, kubernetes provider): the labels are what the
    # daemon watches, `auto-stop-on-startup` puts the pod back to 0 after a boot
    # or a daemon restart. Deliberately no `replicas = 0` here: the k3s addon
    # controller re-applies this manifest and would kill the pod mid-session.
    labels = {
      "sablierapp.dev/enable" = "true";
      "sablierapp.dev/group" = "miam";
    };
  };

  # Public exposure: miam.marcpartensky.com -> the Sablier FRONT (9080), not
  # the pod. A game friends join by room code has nothing to protect (the door
  # has no SSO), and the healthcheck stays on /ping on the front: a probe left
  # on /healthz would wake the pod every 30 s and the scale-to-zero would never
  # hold.
  services.newt.blueprint.proxy-resources.miam = {
    name = "miam";
    protocol = "http";
    full-domain = "miam.marcpartensky.com";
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

  # The door itself: group = the label above, target = the loopback port the
  # portmap CNI publishes while the pod runs. 2 h, not 15 min: the Sablier front
  # only counts HTTP requests, and a game is one WebSocket, so the session would
  # never be renewed and a 15 min door would cut a game mid-evening. 2 h covers a
  # session; the pod still goes to 0 overnight.
  services.sablier.kubernetesFrontedServices.miam = {
    displayName = "Miam";
    publicHost = "miam.marcpartensky.com";
    intraName = "miam";
    target = "http://127.0.0.1:${toString port}";
    sessionDuration = "2h";
  };
}
