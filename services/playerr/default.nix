{
  config,
  lib,
  pkgs,
  ...
}:

# Playerr = the "Radarr of games": self-hosted game library manager and PVR
# inspired by Radarr/Sonarr (upstream binary packaged in ./package.nix, not in
# nixpkgs). Same layout as the rest of the /srv/media stack:
#   library    /srv/media/games            (root folders, renamed by the app)
#   downloads  /srv/media/downloads/playerr (same dataset -> hardlink imports)
#   state      /var/lib/playerr            (config + SQLite, see below)
#   port       8090 on loopback only, Pangolin SSO in front (below)
#
# Unlike Radarr/Sonarr, Playerr has NO authentication at all (no login, no API
# key in the code): the Pangolin SSO is therefore the ONLY door, exactly like
# the *arr stack with auth.method = "External". Consequence to keep in mind:
# any local process reaching 127.0.0.1:8090 on tower opens the full UI.
#
# State directory: Playerr looks for a `config` folder next to the executable
# first (the store, read-only), then falls back to $XDG_CONFIG_HOME/Playerr/
# config (ConfigurationService). The unit points XDG_CONFIG_HOME at
# /var/lib/playerr and StateDirectory pre-creates Playerr/config, so playerr.db
# and every *.json setting land there. On the FIRST start the folder must
# exist: if the application cannot create it, it gives up on the database
# silently and serves an empty app.
#
# Headless is forced twice: DOTNET_RUNNING_IN_CONTAINER=true (the upstream
# Docker signal) selects the Kestrel/ASPNETCORE_URLS branch, and --headless
# covers the other check. Without headless the process tries to open a
# Photino window and never serves. ASPNETCORE_URLS binds loopback only: the
# firewall stays closed and Pangolin is the entry point.
let
  cfg = config.services.playerr;
  port = 8090;
  pkg = pkgs.callPackage ./package.nix { };
in
{
  options.services.playerr = {
    enable = lib.mkEnableOption "Playerr (Radarr for games) on tower";

    port = lib.mkOption {
      type = lib.types.port;
      default = port;
      description = "Loopback port of the Playerr web UI.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.playerr = {
      description = "Playerr - game library manager and PVR (headless)";
      after = [ "network.target" ];
      wantedBy = [ "multi-user.target" ];

      serviceConfig = {
        Type = "simple";
        ExecStart = "${lib.getExe pkg} --headless";
        User = "marc";
        Group = "users";
        StateDirectory = "playerr";
        WorkingDirectory = "/var/lib/playerr";
        Restart = "on-failure";
        RestartSec = 5;
        UMask = "0002";
        Environment = [
          "DOTNET_RUNNING_IN_CONTAINER=true"
          "DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1"
          "ASPNETCORE_ENVIRONMENT=Production"
          "ASPNETCORE_URLS=http://127.0.0.1:${toString cfg.port}"
          "XDG_CONFIG_HOME=/var/lib/playerr"
          "HOME=/var/lib/playerr"
          # The bundle stays byte-identical (package.nix), so its two NEEDED
          # libraries (libz, libstdc++) are resolved at launch instead of by
          # RPATH. Verified: without this the loader refuses the binary.
          "LD_LIBRARY_PATH=${pkgs.zlib}/lib:${pkgs.stdenv.cc.cc.lib}/lib"
        ];
      };

      # The config directory has to exist before the process starts (see the
      # header): StateDirectory only creates /var/lib/playerr itself. The
      # media folders are NOT touched here: services/media + tmpfiles own
      # them (root:media), and the service user must not chmod them.
      preStart = ''
        ${pkgs.coreutils}/bin/install -d -m 0755 /var/lib/playerr/Playerr/config
      '';
    };

    # Shared media (cf. services/media): the library and the download area in
    # the SAME dataset as the rest, so imports are hard links. The folders are
    # created declaratively by services/media; listed here too so a fresh
    # dataset gets them from the start.
    systemd.tmpfiles.rules = [
      "d /srv/media/games 2775 root media -"
      "d /srv/media/downloads/playerr 2770 root media -"
    ];

    # Public exposure via Pangolin (newt, site "tower"): playerr on
    # playerr.marcpartensky.com -> 127.0.0.1:8090. Same blueprint shape as
    # radarr/sonarr; /ping is served by Playerr's SPA fallback (200), so the
    # healthcheck path is kept identical.
    services.newt.blueprint.proxy-resources.playerr = {
      name = "playerr";
      protocol = "http";
      full-domain = "playerr.marcpartensky.com";
      auth.sso-enabled = true;
      auth.auto-login-idp = 1; # idp 1 = Zitadel
      targets = [
        {
          hostname = "127.0.0.1";
          port = cfg.port;
          method = "http";
          healthcheck = {
            enabled = true;
            hostname = "127.0.0.1";
            port = cfg.port;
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

    # No openFirewall: like the other *arr, Playerr stays reachable only from
    # the machine (and via the tunnel/SSO below).
  };
}
