# services/webmail — Roundcube, the web reading interface for marc's mail.
#
# Why this module exists: Stalwart ships NO webmail. Its built-in web UI
# ("Stalwart Management", served on mail.vps.marcpartensky.com) is an
# administration panel: dashboard, accounts, queue, logs, DMARC/TLS reports.
# There is no mailbox view in it, so reading mail in a browser needs a separate
# application: that is Roundcube, on mail.marcpartensky.com.
#
# Shape: an nginx vhost on LOOPBACK only (port 9601) whose TLS and public name
# are handled upstream by Traefik/Pangolin (the Pangolin resource "stalwart"
# targets 127.0.0.1:9601). IMAP/SMTP also stay on loopback (Stalwart 993/465),
# so this service exposes no mail port and needs no certificate of its own.
#
# State: Roundcube's own session/contact tables live in the local PostgreSQL
# cluster of the VPS (role and database created by the module). Nothing of the
# mailbox itself is copied: the webmail is a client, like Thunderbird.
{ config, pkgs, lib, ... }:
let
  # Loopback port of the webmail. 9600 is the zabbix frontend and 80/443 belong
  # to Traefik: nginx must not take either.
  port = 9601;
in
{
  services.roundcube = {
    enable = true;
    hostName = "mail.marcpartensky.com";

    # host = "localhost" selects the module's LOCAL mode: it creates the role and
    # the database itself and connects over the unix socket (/run/postgresql),
    # which is in `trust` on this VPS. No password in the store, then.
    database.username = "roundcube";
    database.dbname = "roundcube";
    database.host = "localhost";

    # Stalwart accepts up to 50 MB of upload; 30 MB leaves room for the +37 %
    # base64 overhead the module adds (services.stalwart, maxSizeUpload).
    maxAttachmentSize = 30;

    # Spell checking: local aspell dictionaries, no third-party service.
    dicts = with pkgs.aspellDicts; [ en fr ];

    extraConfig = ''
      // --- Stalwart, over loopback -----------------------------------------
      // IMAPS 993 and SMTPS 465, exactly like a mail client would use.
      //
      // The AUTH principal is the BARE account name: `marc` authenticates,
      // `marc@marcpartensky.com` is refused with 535 by Stalwart. Hence
      // username_domain left empty, so nothing is appended to what the user
      // types in the login form.
      $config['default_host'] = 'ssl://127.0.0.1';
      $config['default_port'] = 993;
      $config['smtp_server'] = 'ssl://127.0.0.1';
      $config['smtp_port'] = 465;
      $config['smtp_user'] = '%u';
      $config['smtp_pass'] = '%p';
      $config['username_domain'] = "";

      // Loopback only, and Stalwart's certificate names mx1.marcpartensky.com:
      // there is no host name to verify against on 127.0.0.1. Nothing leaves
      // the machine, so the peer check is off rather than pointed at a name.
      $config['imap_conn_options'] = [
        'ssl' => [
          'verify_peer' => false,
          'verify_peer_name' => false,
          'allow_self_signed' => true,
        ],
      ];
      $config['smtp_conn_options'] = $config['imap_conn_options'];

      // --- Interface -------------------------------------------------------
      $config['language'] = 'fr_FR';
      $config['skin'] = 'elastic';
      $config['session_lifetime'] = 60;
      $config['imap_timeout'] = 30;
    '';
  };

  # Traefik terminates TLS for every name of this VPS and owns 80/443: the vhost
  # must not take those ports and must not request a certificate.
  services.nginx.virtualHosts."mail.marcpartensky.com" = {
    listen = [
      {
        addr = "127.0.0.1";
        port = port;
      }
    ];
    forceSSL = false;
    addSSL = false;
    enableACME = false;
  };
}
