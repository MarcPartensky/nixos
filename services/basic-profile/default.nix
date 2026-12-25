# The "basic" profile: what an ordinary person of the infra may open.
#
# Nobody receives a role for it. An app is basic when its door lets every active
# account in:
#
# - An app that signs in through ZITADEL: its project has `projectRoleCheck` off.
#   Jellyfin, Event, RentScout and Wiki are in that case; `open_projects.py`
#   flips the setting. People who sign up by themselves are included, on purpose.
# - An app behind Pangolin alone (Capi, Feishin, Arr...): its resource is
#   attached to the Member role, once per app.
#
# Every other project keeps `projectRoleCheck` on, and its role is what opens it.
# An app whose users share the same data or rights must stay that way.
#
# What is left to do per person is the Pangolin account. Every minute, any ACTIVE
# HUMAN account of ZITADEL never seen before gets one, with the Member role.
#
# - Each account is handled ONCE (state in /var/lib/basic-profile): one removed
#   by hand stays removed.
# - More than `maxPerRun` accounts to complete at once is refused and the unit
#   fails. This only protects the apps behind Pangolin: an account imported as
#   ACTIVE enters the open ZITADEL projects at once, so import people inactive.
# - Deactivated accounts are ignored: ZITADEL already refuses their sign-in.
# - Nobody loses anything here: an Admin of Pangolin is only reported.
#
# Sonarr, Radarr, Hermes and Duplex are left out on purpose: none of them
# separates its users.
#
#   journalctl -u basic-profile          what was given, and to whom
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.basicProfile;

  configFile = (pkgs.formats.json {}).generate "basic-profile.json" {
    zitadel = "https://auth.marcpartensky.com";
    pangolin = "https://api.marcpartensky.com/v1";
    org = "marc";
    idpId = 1; # Zitadel
    zitadelTokenFile = "/run/credentials/basic-profile.service/zitadel";
    pangolinKeyFile = "/run/credentials/basic-profile.service/pangolin";
    inherit (cfg) pangolinRoleId exclude excludePrefixes maxPerRun;
  };
in {
  options.services.basicProfile = {
    enable = lib.mkEnableOption "a Pangolin Member account for every active ZITADEL account";

    pangolinRoleId = lib.mkOption {
      type = lib.types.int;
      default = 2; # Member
      description = "Pangolin role given to the account.";
    };

    exclude = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = ["marc" "sso.probe"];
      description = "Login names that never receive a Pangolin account.";
    };

    excludePrefixes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = ["zz-"];
      description = "Login name prefixes that never receive a Pangolin account (test accounts).";
    };

    maxPerRun = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10;
      description = "Above this number of accounts to complete at once, nothing is given.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.basic-profile = {
      description = "Give a Pangolin account to new ZITADEL accounts";
      after = ["network-online.target"];
      wants = ["network-online.target"];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.python3}/bin/python3 ${./basic_profile.py} ${configFile} /var/lib/basic-profile/state.json";
        DynamicUser = true;
        StateDirectory = "basic-profile";
        LoadCredential = [
          "zitadel:${config.sops.secrets."zitadel_mcp_pat".path}"
          "pangolin:${config.sops.secrets."pangolin_api_key".path}"
        ];
        TimeoutStartSec = "5min";
        ProtectHome = true;
        PrivateDevices = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
      };
    };

    systemd.timers.basic-profile = {
      description = "Look for new ZITADEL accounts every minute";
      wantedBy = ["timers.target"];
      timerConfig = {
        OnBootSec = "3min";
        OnUnitInactiveSec = "1min";
        AccuracySec = "5s";
      };
    };
  };
}
