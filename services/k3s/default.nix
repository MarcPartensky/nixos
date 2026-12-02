{
  pkgs,
  ...
}: {
  # single-node k3s on tower. It hosts the cluster's pods (mnemo today) and
  # nothing else: no ingress in the cluster, TLS is terminated by Pangolin on
  # the VPS side.
  #
  # Rancher is GONE (removed 20/11/2026). Measurement before removal: 1.5 cores
  # continuously for 10 control-plane pods that served no workload (rancher,
  # fleet, capi, turtles, webhook, gitjob), plus a kine datastore that failed to
  # compact every 5 min. The chart, its themed nginx front, its two fixed
  # ClusterIPs (10.43.99.10/.11) and its Pangolin resource went with it. To bring
  # it back, restore the `autoDeployCharts.rancher` block and the
  # `newt.blueprint.proxy-resources.rancher` resource from the git history.
  #
  # Scope:
  #   - keeps coredns (internal DNS) + flannel (vxlan) + kube-proxy
  #   - cuts: traefik, servicelb, local-storage, metrics-server
  #   - kubeconfig in 0644 so the agent can drive the cluster without sudo
  #
  # Cost, measured 28/11/2026 with coredns + one pod: 449 MiB current, 541 MiB
  # peak. MemoryMax is a safeguard, not a budget: it was 6G back when Rancher
  # lived in this cgroup.
  #
  # Debug: kubectl (kubeconfig already in place), cost read from
  # /sys/fs/cgroup/system.slice/k3s.service/{memory.current,cpu.stat}.

  services.k3s = {
    enable = true;
    role = "server";
    extraFlags = [
      "--disable=traefik"
      "--disable=servicelb"
      "--disable=local-storage"
      "--disable=metrics-server"
      "--write-kubeconfig-mode=0644"
    ];
  };

  # The NixOS nftables firewall cuts incoming traffic on the CNI
  # interfaces: without it, coredns and the pods receive nothing.
  networking.firewall.trustedInterfaces = [ "cni0" "flannel.1" ];

  # kubectl for the agent (it does not have marc's home-manager).
  environment.systemPackages = [ pkgs.kubectl ];

  systemd.services.k3s.serviceConfig = {
    Nice = 10;
    CPUWeight = 50;
    # 2G: ~4x the measured peak (541 MiB) and 3x below the old 6G that Rancher
    # needed. Room for one more Rust pod (500 MiB) without an OOM kill.
    MemoryMax = "2G";
  };
}
