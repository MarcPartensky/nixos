# The "basic" profile: what an ordinary person of the infra may open.
#
# Every minute, any ACTIVE HUMAN account of ZITADEL that never received the
# profile gets it: the ZITADEL roles below, plus a Pangolin account with the
# Member role. Creating the account in ZITADEL is therefore enough.
#
# - Each account is handled ONCE per version of the profile (state in
#   /var/lib/basic-profile). An access removed by hand stays removed; changing
#   `roles` here applies the profile again to everybody.
# - More than `maxPerRun` accounts to complete at once is refused and the unit
#   fails: importing an address book must not open the apps to all of it.
# - Deactivated accounts are ignored: ZITADEL already refuses their sign-in.
# - Nobody loses anything here: extra roles are left alone, an Admin of Pangolin
#   is only reported.
#
# Sonarr, Radarr, Hermes and Duplex are left out on purpose: none of them
# separates its users.
#
# The apps behind Pangolin alone (Capi, Feishin, RentScout, Wiki) are attached to
# the Member role in Pangolin itself, not here.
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
    inherit (cfg) roles pangolinRoleId exclude excludePrefixes maxPerRun;
  };
in {
  options.services.basicProfile = {
    enable = lib.mkEnableOption "the basic profile for every active ZITADEL account";

    roles = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {
        jellyfin = "401662258221941036";
        event = "401835224507351340";
        rentscout = "403892945939333420";
        wiki = "399205276126806316"; # project docs-compare
      };
      description = "ZITADEL roles of the profile: role key -> project id.";
    };

    pangolinRoleId = lib.mkOption {
      type = lib.types.int;
      default = 2; # Member
      description = "Pangolin role given to the account.";
    };

    exclude = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = ["marc" "sso.probe"];
      description = "Login names that never receive the profile.";
    };

    excludePrefixes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = ["zz-"];
      description = "Login name prefixes that never receive the profile (test accounts).";
    };

    maxPerRun = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10;
      description = "Above this number of accounts to complete at once, nothing is given.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.basic-profile = {
      description = "Give the basic profile to new ZITADEL accounts";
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
