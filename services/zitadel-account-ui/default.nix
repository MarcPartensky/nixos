# NixOS module: single-page account UI for ZITADEL (account.marcpartensky.com).
#
# Every OIDC client of the instance points its loginV2.baseUri here, so this
# page is the ONE form the user ever sees: it authenticates against the ZITADEL
# session API and sets a `zaccount_session` cookie (30 days) on the account
# domain. Any later app whose session expired is answered silently: /login sees
# the cookie, creates a ZITADEL session for the account and 303s straight back
# to the application, no form, no click. The page also holds the account-wide
# routes: /logout (ends the ZITADEL session) and /whoami (the login name, read
# by the apps that greet the person).
#
# People recover and manage their own access here too: /password/reset (one-time
# link, signs in right after), /password/forgot (emails that link) and /account
# (change password, passkeys).
#
# The providers ACTIVE in ZITADEL's login policy show up as a strip of buttons
# under the form (`src/social.rs`). A first visit creates the account.
#
# It has to be reachable BEFORE anyone is logged in, hence one Pangolin
# resource without SSO (SSO in front of the account page would be a login to
# the account page).
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.zitadelAccountUi;

  configFile = (pkgs.formats.yaml {}).generate "zitadel-account-ui.yml" {
    listen = "127.0.0.1:${toString cfg.port}";
    public_url = "https://${cfg.domain}";
    home_url = cfg.homeUrl;
    aliases_file = cfg.aliasesFile;
    zitadel = {
      api = cfg.zitadelApi;
      host_header = cfg.zitadelHostHeader;
      token_file = cfg.tokenFile;
      org_id = cfg.organizationId;
    };
    brand = {
      title = cfg.brandTitle;
      title_fr = cfg.brandTitleFr;
      subtitle = cfg.brandSubtitle;
      subtitle_fr = cfg.brandSubtitleFr;
    };
    lang = cfg.lang;
    lang_by_country = {FR = "fr";};
    geoip = {
      database = cfg.geoipDatabase;
      lookup = "mmdblookup";
    };
  };
in {
  options.services.zitadelAccountUi = {
    enable = lib.mkEnableOption "single-page account UI for ZITADEL";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ./package.nix {};
      defaultText = lib.literalExpression "pkgs.callPackage ./package.nix {}";
      description = "Package providing bin/zitadel-account-ui.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 9182;
      description = "Loopback port the UI listens on.";
    };

    domain = lib.mkOption {
      type = lib.types.str;
      default = "account.marcpartensky.com";
      description = "Public domain of the account UI (the cookie is scoped to it).";
    };

    homeUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://capi.marcpartensky.com/";
      description = ''
        Where a visitor lands when they open the account domain without an auth
        request: the launcher, not the dashboard. The launcher's own gate then
        either signs them in silently (session alive) or walks them back here
        with an `authRequest`. Never point this at a page that is itself behind
        the gate, or a guest has no front door left.
      '';
    };

    publish = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Declare the Pangolin resource (through the newt blueprint of this host).
        Turn it off if the resource is managed by hand on the controller, to
        avoid a duplicate domain.
      '';
    };

    zitadelApi = lib.mkOption {
      type = lib.types.str;
      default = "http://127.0.0.1:2080";
      description = "ZITADEL API base URL (loopback on the same host).";
    };

    zitadelHostHeader = lib.mkOption {
      type = lib.types.str;
      default = "auth.marcpartensky.com";
      description = "Host header ZITADEL needs to resolve its instance.";
    };

    tokenFile = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/hermes/zitadel-account-ui/login_client_pat";
      description = ''
        File holding the PAT of the ZITADEL service user that carries the
        IAM_LOGIN_CLIENT role. Read on every request, so a PAT rotation needs
        no restart.
      '';
    };

    organizationId = lib.mkOption {
      type = lib.types.str;
      default = "314403750724829190";
      description = ''
        ZITADEL organization whose login policy lists the providers shown on the
        page (Google, Discord...), and where the accounts they bring are created.
        Add one with `add_provider.py`.
      '';
    };

    aliasesFile = lib.mkOption {
      type = lib.types.path;
      default = ./aliases.yml;
      description = ''
        YAML map "extra address -> ZITADEL login name", for the addresses that
        exist on the account but not in ZITADEL. Re-read on each attempt.
      '';
    };

    geoipDatabase = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/hermes/zitadel-account-ui/dbip-country-lite.mmdb";
      description = ''
        DB-IP lite database used to pick the page language from the visitor's
        country (mmdblookup). Empty string disables the lookup.
      '';
    };

    brandTitle = lib.mkOption {
      type = lib.types.str;
      default = "Marc's Infra";
    };

    brandTitleFr = lib.mkOption {
      type = lib.types.str;
      default = "Infra de Marc";
    };

    brandSubtitle = lib.mkOption {
      type = lib.types.str;
      default = "All your tools, one account.";
    };

    brandSubtitleFr = lib.mkOption {
      type = lib.types.str;
      default = "Tes outils, un seul compte.";
    };

    lang = lib.mkOption {
      type = lib.types.enum ["fr" "en"];
      default = "en";
      description = "Default language; visitors from FR get `lang_by_country`.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.etc."zitadel-account-ui/aliases.yml".source = cfg.aliasesFile;

    systemd.services.zitadel-account-ui = {
      description = "Single-page account UI for ZITADEL";
      wantedBy = ["multi-user.target"];
      after = ["network.target" "zitadel.service"];
      wants = ["zitadel.service"];
      restartTriggers = [configFile];
      serviceConfig = {
        ExecStart = "${cfg.package}/bin/zitadel-account-ui ${configFile}";
        # Runs as hermes: the login-client PAT and the geoip database live in
        # his state dir (0600/0644, outside the store because they are a secret
        # and an 8 MB download). Nothing else of his is reachable from here.
        User = "hermes";
        Group = "hermes";
        Restart = "always";
        RestartSec = 3;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "full";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
        SystemCallFilter = ["@system-service"];
      };
    };

    services.newt.blueprint.proxy-resources = lib.mkIf cfg.publish {
      zitadel-account = {
        name = "zitadel-account";
        protocol = "http";
        full-domain = cfg.domain;
        auth.sso-enabled = false;
        targets = [
          {
            hostname = "127.0.0.1";
            port = cfg.port;
            method = "http";
            healthcheck = {
              enabled = true;
              hostname = "127.0.0.1";
              port = cfg.port;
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
    };
  };
}
