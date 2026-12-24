{
  config,
  lib,
  pkgs,
  hostName ? "tower",
  ...
}: let
  cfg = config.my.thunderbird;
  # Stalwart host whose name is in the Let's Encrypt certificate SANs
  # (mail.vps.marcpartensky.com, marcpartensky.com, mx1.marcpartensky.com).
  # mail.marcpartensky.com is Roundcube only and fails hostname checks on
  # IMAP 993 / SMTP 465.
  mailHost = "mail.vps.marcpartensky.com";

  # Official Catppuccin Thunderbird theme (Mocha + Lavender, the same .xpi
  # as on the Mac): installed by the catppuccin/nix enrollment below
  # (catppuccin.thunderbird with profile = "default", i.e. our own profile,
  # not an extra catppuccin-* profile), and activated by pref here.
  themeId = "{e3f32d78-0bfe-51f7-a93b-6da02ca3c2c9}";

  # Shared Stalwart account shape. Auth login is the bare principal, never
  # the full address (535 with the address). Passwords are never declared:
  # Thunderbird asks once per account at first launch and stores them in
  # its own login manager, like on the Mac.
  stalwartAccount = {
    login,
    realName,
    primary ? false,
  }: {
    inherit realName primary;
    address = "${login}@marcpartensky.com";
    userName = login;
    flavor = "plain";
    thunderbird.enable = true;
    thunderbird.settings = id: {
      "mail.server.server_${id}.authMethod" = 3;
      "mail.server.server_${id}.check_new_mail" = true;
      "mail.server.server_${id}.check_time" = 10;
      "mail.server.server_${id}.login_at_startup" = true;
      "mail.server.server_${id}.news.max_group_posts" = 0;
      # Special-folder URIs the HM module does not emit. Host here is the
      # certificate-valid name, so these follow it if it ever changes.
      "mail.identity.id_${id}.draft_folder" = "imap://${login}@${mailHost}/Drafts";
      "mail.identity.id_${id}.fcc_folder" = "imap://${login}@${mailHost}/Sent Items";
      "mail.identity.id_${id}.stationery_folder" = "imap://${login}@${mailHost}/Templates";
      "mail.identity.id_${id}.archive_folder" = "imap://${login}@${mailHost}/Archive";
      "mail.server.server_${id}.spamActionTargetAccount" = "account_${id}";
      "mail.server.server_${id}.spamActionTargetFolder" = "imap://${login}@${mailHost}/Junk Mail";
      "mail.server.server_${id}.junkMode" = 1;
    };
    thunderbird.perIdentitySettings = id: {
      # Same reply layout as the Mac profile.
      "mail.identity.id_${id}.reply_on_top" = 1;
      "mail.identity.id_${id}.sig_bottom" = true;
      "mail.identity.id_${id}.doBcc" = false;
    };
    imap = {
      host = mailHost;
      port = 993;
      tls.enable = true;
      tls.useStartTls = false;
      authentication = "plain";
    };
    smtp = {
      host = mailHost;
      port = 465;
      tls.enable = true;
      tls.useStartTls = false;
      authentication = "plain";
    };
    folders = {
      inbox = "Inbox";
      sent = "Sent Items";
      drafts = "Drafts";
      trash = "Deleted Items";
    };
  };
in {
  options.my.thunderbird = {
    enable = lib.mkEnableOption "Thunderbird (Stalwart mail client)";
  };

  config = lib.mkIf cfg.enable {
    # Official theme enrollment, on our own profile (single profile total).
    # flavor/accent inherit the global catppuccin settings (mocha/lavender).
    catppuccin.thunderbird = {
      enable = true;
      profile = "default";
    };

    programs.thunderbird = {
      enable = true;
      profiles.default = {
        isDefault = true;
        settings = {
          "toolkit.legacyUserProfileCustomizations.stylesheets" = true;
          "extensions.autoDisableScopes" = 0;
          # The .xpi theme ships without styles.css (theme_experiment only),
          # so Thunderbird marks it userDisabled and never activates it from
          # prefs alone. Force the enabled state via the native theme prefs;
          # the enrollment above still installs the file in the profile.
          "extensions.activeThemeID" = themeId;
          "browser.theme.content-theme" = 1;
          "lightweightThemes.selectedThemeID" = themeId;
          "lightweightThemes.usedThemes" = builtins.toJSON [
            {
              id = themeId;
              name = "catppuccin-mocha-lavender";
            }
          ];
          "extensions.enabledThemeID" = themeId;
        };
        # Same account order as the Mac profile.
        accountsOrder = ["marc" "pro" "marc-gmail" "marc-sgcib" "spam" "noreply"];
      };
    };

    # marc@marcpartensky.com on Stalwart (anywhere VPS), primary account.
    accounts.email.accounts.marc =
      stalwartAccount {login = "marc"; realName = "Marc Partensky"; primary = true;};

    # pro@ on the same Stalwart server. Display name "Pro" as on the Mac.
    accounts.email.accounts.pro =
      stalwartAccount {login = "pro"; realName = "Pro";};

    # spam@ / noreply@ on the same server (own principals, own passwords).
    accounts.email.accounts.spam =
      stalwartAccount {login = "spam"; realName = "Spam";};
    accounts.email.accounts.noreply =
      stalwartAccount {login = "noreply"; realName = "NoReply";};

    # Gmail: Google account (marc.partensky@gmail.com), OAuth2.
    # flavor "gmail.com" makes HM emit authMethod 10 (OAuth2), is_gmail and
    # the imap.gmail.com / smtp.gmail.com hosts; userName is the full
    # address. No app password or token is declared: Thunderbird runs the
    # Google OAuth flow at first launch.
    accounts.email.accounts.marc-gmail = {
      address = "marc.partensky@gmail.com";
      realName = "Marc Partensky";
      userName = "marc.partensky@gmail.com";
      flavor = "gmail.com";
      thunderbird.enable = true;
      imap = {
        host = "imap.gmail.com";
        port = 993;
        tls.enable = true;
        tls.useStartTls = false;
        authentication = "xoauth2";
      };
      smtp = {
        host = "smtp.gmail.com";
        port = 465;
        tls.enable = true;
        tls.useStartTls = false;
        authentication = "xoauth2";
      };
    };

    # SG Cib (Societe Generale) via Outlook/Exchange Online (EWS).
    # flavor "outlook.office365.com" only fills host defaults; the EWS
    # block is what Thunderbird actually uses (type "ews", port 443), same
    # as the Mac profile (outlook.office365.com, STARTTLS). SMTP stays on
    # smtp.office365.com:587. Modern auth: Thunderbird OAuth at first
    # launch, no secret declared.
    accounts.email.accounts.marc-sgcib = {
      address = "marc.partensky@sgcib.com";
      realName = "Marc Partensky";
      userName = "marc.partensky@sgcib.com";
      flavor = "outlook.office365.com";
      thunderbird.enable = true;
      ews = {
        host = "outlook.office365.com";
        serviceDescriptionURL = "https://outlook.office365.com/EWS/Exchange.asmx";
        authentication = "xoauth2";
        tls.enable = true;
        tls.useStartTls = true;
      };
      imap = {
        host = "outlook.office365.com";
        port = 993;
        tls.enable = true;
        tls.useStartTls = true;
        authentication = "xoauth2";
      };
      smtp = {
        host = "smtp.office365.com";
        port = 587;
        tls.enable = true;
        tls.useStartTls = true;
        authentication = "xoauth2";
      };
    };

    # Default mail client for mailto: links.
    xdg.mimeApps.defaultApplications = lib.mkIf (hostName == "laptop") {
      "x-scheme-handler/mailto" = ["thunderbird.desktop"];
    };
  };
}
