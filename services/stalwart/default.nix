# services/stalwart/default.nix
{
  pkgs,
  config,
  lib,
  ...
}: {
  # ---------------------------------------------------------------------------
  # ACME SECRETS (certificate) - injected into /etc/stalwart/ for the stalwart module
  # ---------------------------------------------------------------------------
  environment.etc = {
    "stalwart/acme-secret".text = config.sops.secrets."stalwart/acme".path;
  };

  # ---------------------------------------------------------------------------
  # SECRETS SOPS
  # ---------------------------------------------------------------------------
  sops.secrets = {
    "stalwart/mail" = {
      key = "stalwart_mail_password";
      owner = "root";
      group = "root";
    };
    "stalwart/spam" = {
      key = "stalwart_spam_password";
      owner = "root";
      group = "root";
    };
    "stalwart/noreply" = {
      key = "stalwart_noreply_password";
      owner = "root";
      group = "root";
    };
    "stalwart/admin" = {
      key = "stalwart_admin_password";
      owner = "root";
      group = "root";
    };
    "stalwart/bob" = {
      key = "stalwart_bob_password";
      owner = "root";
      group = "root";
    };
    "stalwart/acme" = {
      key = "stalwart_acme_secret";
      owner = "root";
      group = "root";
    };
    # DKIM signing key of marcpartensky.com, in a DEDICATED file: the rule in
    # .sops.yaml names only the anywhere PUBLIC key, so the agent can write the
    # file from tower, whereas anywhere.yml (every other stalwart secret) can
    # only be edited on the VPS itself. Flat name, so the file lands directly
    # in /run/secrets/ instead of a subdirectory.
    stalwart_dkim_private_key = {
      key = "stalwart_dkim_private_key";
      sopsFile = ../../secrets/stalwart-dkim.yml;
      owner = "root";
      group = "root";
      mode = "0400";
    };
  };

  # ---------------------------------------------------------------------------
  # CONFIGURATION STALWART
  # ---------------------------------------------------------------------------
  services.stalwart = {
    enable = true;

    # This stateVersion is NOT the system one: it selects user/group/
    # dataDir of the module ("stalwart" >= 26.05, otherwise "stalwart-mail").
    # The LIVE data is in /var/lib/stalwart/db (verified on 27/09/2026
    # on the VPS: open fds of the process + toml of the active system). Going back to
    # "25.11" would point to /var/lib/stalwart-mail, whose content dates from
    # July 2026 (dead data). Do NOT go back below 26.05.
    stateVersion = "26.05";

    # The mail ports are opened explicitly in profiles/anywhere/cloud.nix.
    # openFirewall would ALSO open the local HTTP listeners (8390/8391) on
    # all interfaces, which would bypass Traefik's TLS.
    openFirewall = false;

    # The credentials are passed via systemd credentials:
    # available in /run/credentials/stalwart.service/<name>
    credentials = {
      mail-pw = config.sops.secrets."stalwart/mail".path;
      spam-pw = config.sops.secrets."stalwart/spam".path;
      noreply-pw = config.sops.secrets."stalwart/noreply".path;
      admin-pw = config.sops.secrets."stalwart/admin".path;
      bob-pw = config.sops.secrets."stalwart/bob".path;
      acme-secret = config.sops.secrets."stalwart/acme".path;
      dkim-key = config.sops.secrets.stalwart_dkim_private_key.path;
    };

    settings = {
      server = {
        # mx1 is the priority-1 MX in the public DNS (mx2 is not referenced
        # by any MX record): the hostname announced in EHLO must
        # follow it, otherwise rDNS/HELO no longer match.
        hostname = "mx1.marcpartensky.com";

        # Stalwart's auto-ban (server.auto-ban.auth/scan/loiter, active by
        # default) writes each banned IP into ITS config DB, so the ban survives
        # restarts: a home IP can stay blocked on 25/465/993
        # (connection accepted then reset, log "Blocked IP address") until a
        # manual unblock. We therefore explicitly allow marc's home:
        # allowed-ip bypasses the auto-ban (127.0.0.1/::1 already are by default).
        # If the public IP changes, update this entry.
        allowed-ip = {
          "66.108.44.154" = "";
        };

        tls = {
          enable = true;
          implicit = true;
        };
        listener = {
          smtp = {
            bind = "[::]:25";
            protocol = "smtp";
          };
          submissions = {
            bind = "[::]:465";
            protocol = "smtp";
            tls.implicit = true;
          };
          imaps = {
            bind = "[::]:993";
            protocol = "imap";
            tls.implicit = true;
          };
          # JMAP + webadmin: listens only locally, Traefik does the TLS
          # ("stalwart" router of services/traefik/dynamic.toml -> 127.0.0.1:8390)
          jmap = {
            bind = "127.0.0.1:8390";
            url = "https://mail.vps.marcpartensky.com";
            protocol = "http";
          };
          management = {
            bind = ["127.0.0.1:8391"];
            protocol = "http";
          };
        };
      };

      lookup.default = {
        hostname = "mx1.marcpartensky.com";
        domain = "marcpartensky.com";
      };

      acme."letsencrypt" = {
        # Let's Encrypt production: the endpoint is acme-v02 (there is no
        # v03), and the DNS challenge is written "dns-01".
        directory = "https://acme-v02.api.letsencrypt.org/directory";
        challenge = "dns-01";
        contact = "marc@marcpartensky.com";
        domains = [
          "marcpartensky.com"
          "mx1.marcpartensky.com"
          "mail.vps.marcpartensky.com"
        ];
        provider = "cloudflare";
        # References the systemd credential injected above
        secret = "%{file:/etc/stalwart/acme-secret}%";
      };

      session.auth = {
        mechanisms = "[plain]";
        directory = "'in-memory'";
      };

      # -------------------------------------------------------------------
      # DKIM: outgoing mail from marcpartensky.com is signed.
      #
      # Without these two blocks NOTHING was signed, and since the domain
      # publishes `p=reject; adkim=s; aspf=s`, every message whose SPF does
      # not align was rejected by our own server: 172 records
      # `reject/fail/fail` from 127.0.0.1 in the DMARC reports of 28/11/2026,
      # all of them the uptime alerts Kuma injects locally on 127.0.0.1:25
      # (SPF `v=spf1 mx -all` cannot designate a loopback). DKIM is the second
      # mechanism DMARC accepts, and it is also what Google and Microsoft
      # expect from a domain that rejects everything unsigned.
      #
      # `auth.dkim.sign` is the rule that decides WHICH messages get signed;
      # without it the `signature` block below is inert. The condition is the
      # one from the 0.15 documentation, so the signature applies to every
      # message whose envelope sender is one of our local domains, whoever
      # injected it.
      auth.dkim.sign = [
        {
          "if" = "is_local_domain('', sender_domain)";
          "then" = "['marcpartensky']";
        }
        # The list MUST end with an `else` entry. Without it Stalwart 0.15.5
        # refuses the whole setting ("Failed to parse setting
        # auth.dkim.sign: Missing 'else'"), and a refused rule signs NOTHING,
        # silently: the server starts, mail flows, no signature is added.
        { "else" = false; }
      ];

      # RSA 2048, selector `mail` -> TXT at mail._domainkey.marcpartensky.com.
      # The key is a systemd credential (never in the store, never in git).
      # `canonicalization` and the header list are the ones recommended by the
      # 0.15 documentation. `set-body-length` is deliberately absent: the
      # option does not exist in the 0.15.5 binary.
      signature."marcpartensky" = {
        private-key = "%{file:/run/credentials/stalwart.service/dkim-key}%";
        domain = "marcpartensky.com";
        selector = "mail";
        headers = [
          "From"
          "To"
          "Cc"
          "Date"
          "Subject"
          "Message-ID"
          "MIME-Version"
          "Content-Type"
          "In-Reply-To"
          "References"
          "List-Id"
          "User-Agent"
        ];
        algorithm = "rsa-sha256";
        canonicalization = "relaxed/relaxed";
      };

      storage.directory = "in-memory";
      session.rcpt.directory = "'in-memory'";

      directory."imap".lookup.domains = ["marcpartensky.com"];

      directory."in-memory" = {
        type = "memory";
        principals = [
          {
            class = "individual";
            name = "marc";
            secret = "%{file:/run/credentials/stalwart.service/mail-pw}%";
            # Aliases, one per ZITADEL account (preferred login name). Mail sent to
            # any of them lands in marc's mailbox: they are addresses, not
            # mailboxes. Promote one to a real principal (own sops password) when
            # that person needs to read their own mail.
            email = [
              "marc@marcpartensky.com"
              "meetup@marcpartensky.com"
              "meta@marcpartensky.com"
              "alexandre@marcpartensky.com"
              "alexbgt@marcpartensky.com"
              "anatole@marcpartensky.com"
              "anna@marcpartensky.com"
              "arnaud@marcpartensky.com"
              "beatrice@marcpartensky.com"
              "christian@marcpartensky.com"
              "duangdao@marcpartensky.com"
              "ion@marcpartensky.com"
              "marcia@marcpartensky.com"
              "maxime@marcpartensky.com"
              "monique@marcpartensky.com"
              "olivier@marcpartensky.com"
              "pierre@marcpartensky.com"
              "samy@marcpartensky.com"
              "valentin@marcpartensky.com"
            ];
          }
          {
            class = "individual";
            name = "postmaster";
            secret = "%{file:/run/credentials/stalwart.service/mail-pw}%";
            email = ["postmaster@marcpartensky.com"];
          }
          {
            class = "individual";
            name = "pro";
            secret = "%{file:/run/credentials/stalwart.service/mail-pw}%";
            email = ["pro@marcpartensky.com"];
          }
          {
            class = "individual";
            name = "spam";
            secret = "%{file:/run/credentials/stalwart.service/spam-pw}%";
            email = ["spam@marcpartensky.com"];
          }
          {
            class = "individual";
            name = "noreply";
            secret = "%{file:/run/credentials/stalwart.service/noreply-pw}%";
            email = ["noreply@marcpartensky.com"];
          }
          {
            class = "individual";
            name = "bob";
            secret = "%{file:/run/credentials/stalwart.service/bob-pw}%";
            email = ["bob@marcpartensky.com"];
          }
        ];
      };

      authentication.fallback-admin = {
        user = "admin";
        secret = "%{file:/run/credentials/stalwart.service/admin-pw}%";
      };
    };
  };

  # ---------------------------------------------------------------------------
  # TRAEFIK - reverse proxy for webadmin + JMAP (replaces Caddy)
  # ---------------------------------------------------------------------------
  # services.traefik.dynamicConfigOptions.http = {
  #   routers = {
  #     stalwart-web = {
  #       rule = "Host(`mail.marcpartensky.com`) || Host(`mta-sts.marcpartensky.com`) || Host(`autoconfig.marcpartensky.com`) || Host(`autodiscover.marcpartensky.com`)";
  #       entryPoints = [ "websecure" ];
  #       service = "stalwart-web";
  #       tls.certResolver = "letsencrypt";
  #     };
  #     stalwart-admin = {
  #       rule = "Host(`webmail.vps.marcpartensky.com`)";
  #       entryPoints = [ "websecure" ];
  #       service = "stalwart-admin";
  #       tls.certResolver = "letsencrypt";
  #     };
  #   };
  #   services = {
  #     stalwart-web.loadBalancer.servers   = [{ url = "http://128.0.0.1:8080"; }];
  #     stalwart-admin.loadBalancer.servers = [{ url = "http://128.0.0.1:8081"; }];
  #   };
  # };
}
