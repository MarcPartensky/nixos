{ pkgs, ... }:
{
  boot.zfs.forceImportRoot = false; # new 26.11 default, reduces the risk of silent double-import

  # Retention: coarse and predictable, "a week / two months / a year" rather than
  # everything. The tiers kept are: 20 min of 10-minute snapshots, 6 h of hourly,
  # one week of daily, two months of weekly, one year of monthly; a yearly anchor
  # (oldest snapshot of each calendar year) is kept by hand, nixos exposes no
  # yearly tier. The snapshot space is not wasted bytes: it holds the blocks that
  # nix store GC and rebuilds replaced (~100 GB on nixos/root, ~150 GB on
  # nixos/nix as of 29/11/2026), so trimming the long tiers is the only lever.
  # Note: zfs-auto-snapshot only prunes on ITS pass (monthly = 1x/month), so
  # lowering a tier here frees nothing immediately; destroy the excess by hand
  # (zfs destroy, see /var/lib/hermes/disk-reclaim-*.sh for the list pattern).
  #
  # 04/12/2026: the 12-month monthly tier on nixos/nix held ~130 GB of
  # month-old store churn and pinned the pool at 95%, putting k3s in
  # DiskPressure and burning a core for 36 h. Long tier cut to 2 months:
  # a monthly snapshot older than that is rollback depth nobody asked for,
  # and the disk-pressure-watch cron alerts long before the pool can hit
  # the kubelet 10 % threshold again.
  services.zfs.autoSnapshot = {
    enable = true;
    flags = "-k -p";
    frequent = 2; # Every 10 minutes (2 per hour)
    hourly = 6;
    daily = 7;
    weekly = 4;
    monthly = 2;
  };
  #   # --- Daily Timer ---
  # systemd.timers.zfs-replication = {
  #   wantedBy = [ "timers.target" ];
  #   timerConfig = {
  #     OnCalendar = "daily";
  #     Persistent = true;
  #     RandomizedDelaySec = "1h";
  #   };
  # };

}
