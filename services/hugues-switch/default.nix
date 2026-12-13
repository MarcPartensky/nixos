{
  config,
  lib,
  pkgs,
  ...
}: let
  # Remote coupe-circuit for Hugues's PC.
  #
  # Chain: phone app -> https://switch.marcpartensky.com (Pangolin/newt, no SSO:
  # the app carries its own password) -> this relay (tower, loopback 9145) ->
  # ssh -L 2299 -> the VPS loopback 2284 (reverse tunnel opened by the PC,
  # key switch_ed25519) -> the PC's loopback 8099 (`switch-api.ps1`) ->
  # `hermes-access.ps1 -Action Status|On|Off`.
  #
  # The relay holds no shell on the PC: the PC API only accepts those three
  # verbs, so the phone can cut the access but cannot run anything there.
  port = 9145;
  forwardPort = 2299; # local end of the ssh tunnel, on tower
  pcApiPort = 2284; # the VPS side, opened by the PC's reverse tunnel
  sshUser = "root";
  sshHost = "marcpartensky.com";
in {
  users.users.hugues-switch = {
    isSystemUser = true;
    group = "hugues-switch";
    home = "/var/lib/hugues-switch";
    shell = pkgs.bash;
    description = "relay of the remote coupe-circuit (Hugues's PC)";
  };
  users.groups.hugues-switch = {};

  sops.secrets.hugues_switch_pc_token = {
    sopsFile = ../../secrets/hugues-switch.yml;
    key = "pc_token";
    owner = "hugues-switch";
    mode = "0400";
  };
  sops.secrets.hugues_switch_password_hash = {
    sopsFile = ../../secrets/hugues-switch.yml;
    key = "password_hash";
    owner = "hugues-switch";
    mode = "0400";
  };
  # Dedicated key of the tower -> VPS forward, so that it is NOT one of the
  # keys `hermes-access.ps1 -Action Off` looks at on the PC.
  sops.secrets.hugues_switch_relay_key = {
    sopsFile = ../../secrets/hugues-switch.yml;
    key = "relay_private_key";
    owner = "hugues-switch";
    mode = "0400";
  };

  # The ssh tunnel that publishes the PC API on this host's loopback. It dies
  # when the PC cuts the access (that is the point) and reconnects on its own
  # once the PC is back: User=Restart handles both directions.
  systemd.services.hugues-switch-forward = {
    description = "ssh forward to the coupe-circuit API on Hugues's PC (VPS 2284)";
    wantedBy = ["multi-user.target"];
    wants = ["network-online.target" "sops-nix.service"];
    after = ["network-online.target" "sops-nix.service"];
    serviceConfig = {
      Type = "simple";
      User = "hugues-switch";
      Group = "hugues-switch";
      StateDirectory = "hugues-switch";
      StateDirectoryMode = "0750";
      ExecStart = lib.escapeShellArgs [
        "${pkgs.openssh}/bin/ssh"
        "-N"
        "-T"
        "-o" "BatchMode=yes"
        "-o" "ExitOnForwardFailure=yes"
        "-o" "ServerAliveInterval=30"
        "-o" "ServerAliveCountMax=3"
        # A shared control socket makes the forward die with whoever opened it
        # (measured on the VNC tunnel: 467 ms). Never reuse one here.
        "-o" "ControlMaster=no"
        "-o" "ControlPath=none"
        "-o" "IdentitiesOnly=yes"
        "-i" "${config.sops.secrets.hugues_switch_relay_key.path}"
        "-o" "UserKnownHostsFile=%S/hugues-switch/known_hosts"
        "-o" "StrictHostKeyChecking=accept-new"
        "-L" "127.0.0.1:${toString forwardPort}:127.0.0.1:${toString pcApiPort}"
        "-p" "22"
        "${sshUser}@${sshHost}"
      ];
      Restart = "always";
      RestartSec = 10;
      # Loop only, no privilege, no home.
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
      MemoryDenyWriteExecute = true;
      LockPersonality = true;
    };
  };

  systemd.services.hugues-switch = {
    description = "relay of the remote coupe-circuit (Hugues's phone app)";
    wantedBy = ["multi-user.target"];
    after = ["network-online.target" "sops-nix.service"];
    wants = ["network-online.target"];
    serviceConfig = {
      Type = "simple";
      User = "hugues-switch";
      Group = "hugues-switch";
      StateDirectory = "hugues-switch";
      StateDirectoryMode = "0750";
      ExecStart = "${pkgs.python3}/bin/python3 ${./relay.py}";
      Environment = [
        "HS_PORT=${toString port}"
        "HS_STATE=/var/lib/hugues-switch"
        "HS_PC_URL=http://127.0.0.1:${toString forwardPort}"
        "HS_PC_TOKEN_FILE=${config.sops.secrets.hugues_switch_pc_token.path}"
        "HS_PASSWORD_HASH_FILE=${config.sops.secrets.hugues_switch_password_hash.path}"
        "HS_SESSION_DAYS=180"
      ];
      Restart = "always";
      RestartSec = 3;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
      RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
      ReadWritePaths = ["/var/lib/hugues-switch"];
    };
  };

  # Public domain of the app. SSO disabled on purpose: the app logs in with its
  # own password (Marc's choice: password only, no second factor), and a
  # Pangolin/OIDC redirect cannot be followed by a native HTTP client.
  services.newt.blueprint.proxy-resources.hugues-switch = {
    name = "hugues-switch";
    protocol = "http";
    full-domain = "switch.marcpartensky.com";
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
          path = "/healthz";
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
      message = "hugues-switch: port ${toString port} must not be open at the firewall (Pangolin access only).";
    }
  ];
}
