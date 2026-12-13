{ config, lib, pkgs, inputs, ... }:
let
  pangolin = inputs.unstable.fosrl-pangolin;
in
{

  networking.firewall = {
    enable = true;

    allowedTCPPorts = [
      # --- Web & Reverse Proxy ---
      80   # HTTP (ACME & Redirect)
      443  # HTTPS (Webmail & Management)

      # --- Stalwart Mail Server ---
      # services.stalwart.openFirewall is false: these ports are the
      # authoritative list. JMAP/webadmin (8390) and management (8391) listen
      # on 127.0.0.1 and go out through Traefik, so nothing to open for them.
      25   # SMTP (mail reception)
      465  # SMTP Submissions (client sending)
      993  # IMAP secure (client reading)


      # --- Your other services ---
      8080 8081 8082 8083 # Pangolin / Apps
      # 5432 was open on a PUBLIC IP until 06/12/2026. Nothing remote ever
      # connected: every client of this cluster is on loopback or the unix
      # socket. The port was scanned anyway (97 "no pg_hba.conf entry" in 7
      # days, 81 of them from 117.211.198.177) and answered in clear. Closed
      # here, and `listen_addresses` is pinned to 127.0.0.1 in this file.
      3000 3002 3008
      2022 # Eternal Terminal
    ];
  };


  # Nothing on this VPS connects to Postgres over the network: vaultwarden,
  # gotify, zabbix, pangolin and zitadel are all on loopback or the unix socket.
  # services/zitadel sets enableTCPIP = true, which defaults listen_addresses to
  # "*"; on a public IP that is a needless listener (verified 06/12/2026:
  # allowTCPIP had it answering on 104.129.12.158:5432).
  # mkForce: services/zitadel sets enableTCPIP = true, which defines that same
  # option as "*" at normal priority; without mkForce the eval aborts with
  # "conflicting definition values". Zitadel itself only ever connects from
  # 127.0.0.1 (its hba lines are 127.0.0.1/32 and ::1/128), so nothing here
  # needs the wildcard listener.
  services.postgresql.settings.listen_addresses = lib.mkForce "127.0.0.1";

  # 46 G disk, and /root is 0700: pg_dump cannot write there. The module
  # default is tower's /root/backup/nextcloud (see services/postgres).
  services.postgresqlBackup.location = "/var/backup/postgresql";

  # networking.wireguard.enable = true;
  # networking.wireguard.interfaces = {
  #   wg0 = {
  #     privateKey = "UEKfQ6iKyIWlbkPuD60sqLt1BZ3ceQYUy44PZMczqHw=";       # server or client private key
  #     address = [ "10.0.0.1/24" ];                 # your WG subnet
  #     listenPort = 51820;                           # optional, default 51820
  #     peers = [
  #       {
  #         publicKey = "Jlur6sLameyTQJHdTGcEp9oT3bfCplgCNuSxNJwlzz0=";
  #         allowedIPs = [ "10.0.0.2/32" ];           # peer address
  #         endpoint = "1.2.3.4:51820";               # optional
  #         persistentKeepalive = 25;                 # optional, for NAT
  #       }
  #     ];
  #   };
  # };
}
