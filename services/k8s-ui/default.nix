# services/k8s-ui/default.nix
# Two Kubernetes UIs for marc's phone, on the tailnet, no auth prompt:
# Headlamp (kubernetes-sigs, Apache-2.0) and Radar (Apache-2.0).
#
# Why not in-cluster: this k3s has NO ingress, NO servicelb and NO metrics
# server (cf. services/k3s), so an in-cluster UI would have to be published
# through a NodePort (open on every interface) and Headlamp would still ask for
# a ServiceAccount token at login. Both binaries also run outside the cluster
# by design: pointed at a kubeconfig, Headlamp behaves exactly like its desktop
# app (no login screen) and Radar serves its full UI from the single binary.
#
# Exposure: --network=host + an explicit bind address, so each UI listens on
# the tailnet address ONLY. Nothing is published on the LAN, and no firewall
# port is opened here: tailscale0 is a trusted interface (services/tailscale),
# the default input policy drops everything else.
#
# Credentials: /etc/rancher/k3s/k3s.yaml, mounted read-only (it is 0644 by
# design, cf. services/k3s). Both UIs therefore carry cluster-admin. That is
# acceptable for a phone-only homelab UI: they are unreachable from the LAN and
# from the internet, and Pangolin is never pointed at them.
#
# Why containers and not a nixpkgs package: neither is packaged (headlamp in
# nixpkgs is the Electron desktop app, ~300 MB of Chromium), and an image change
# costs no eval.
{
  pkgs,
  ...
}: let
  tailnetIP = "100.64.0.3";
  k3sConfig = "/etc/rancher/k3s/k3s.yaml";
in {
  # k3s pods (were rootful podman). hostNetwork: each UI binds an explicit
  # tailnet address itself, so nothing is published on the LAN.
  services.k3sApps = {
    # Headlamp: the richest UI (YAML edit, pod logs, exec, Helm through a
    # plugin). -listen-addr takes a bare address: the server joins it with the
    # default port 4466, so "100.64.0.3:4466" is rejected as a hostname.
    headlamp = {
      image = "ghcr.io/headlamp-k8s/headlamp:v0.46.0";
      cmd = [
        "-kubeconfig=${k3sConfig}"
        "-listen-addr=${tailnetIP}"
      ];
      volumes = ["${k3sConfig}:${k3sConfig}:ro"];
      ports = [{containerPort = 4466;}];
      limits.memory = "256Mi";
    };

    # Radar: topology, event timeline, Helm, audit checks, MCP server.
    # -allowed-hosts is mandatory: a non-loopback unauthenticated listener
    # refuses requests whose Host header is not listed (DNS rebinding guard),
    # and the phone dials the tailnet IP.
    radar = {
      image = "ghcr.io/skyhook-io/radar:latest";
      pull = "newer";
      cmd = [
        "--kubeconfig=${k3sConfig}"
        "--listen-address=${tailnetIP}"
        "--no-browser"
        "--allowed-hosts=${tailnetIP},tower.ts.marcpartensky.com"
      ];
      volumes = ["${k3sConfig}:${k3sConfig}:ro"];
      ports = [{containerPort = 9280;}];
      limits.memory = "256Mi";
    };
  };
}
