{ config, lib, pkgs, ... }: {
  # The k3s-apps capability (services/k3s-apps) rides with the cluster itself, so
  # a module can declare services.k3sApps.<name> without every profile having to
  # list the import (it was lost twice in a concurrent rewrite of the profile).
  imports = [../k3s-apps];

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
      # The API certificate is what a phone client (kubenav) verifies, so the
      # address it dials must be in the SAN list, not just 127.0.0.1 and the
      # LAN IP. Dialing 100.64.0.3 without this line fails on
      # "x509: certificate is valid for 10.43.0.1, 127.0.0.1, 192.168.1.44, ...,
      # not 100.64.0.3" and the only workaround left is to disable TLS
      # verification, which is not acceptable for a cluster-admin credential.
      "--tls-san=100.64.0.3"
      "--tls-san=tower.ts.marcpartensky.com"
      # Eviction threshold. The kubelet default is nodefs.available<10%, i.e.
      # 54 GiB on this 543 GiB root dataset — a budget tower never keeps free
      # (media and the agent's data live on the same pool). Measured 09/12/2026:
      # at 37 GiB free the node took disk-pressure:NoSchedule, evicted every pod
      # and the whole cluster (capibara, city-events, trek, wiki) went Pending.
      # 16 GiB on this dataset: measured, DiskPressure stayed True at 16.7 GiB
      # free, so the threshold below is absolute, not a percentage.
      "--kubelet-arg=eviction-hard=nodefs.available<12Gi,nodefs.inodesFree<2%,imagefs.available<12Gi,memory.available<100Mi,pid.available<5%"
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
    # Covers the control plane only: pods run in their own kubepods.slice
    # cgroups (measured 09/12/2026: k3s.service 868 MiB, all pods 3.6 GiB), so
    # this is not a budget for the workloads. 3G = 3.5x the measured need.
    MemoryMax = "3G";
  };
}
