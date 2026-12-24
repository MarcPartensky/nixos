{ pkgs, config, lib, ... }:

let
  # TLS material for postgres, generated ON THE HOST at start.
  # History: the pair used to come from sops (postgres_crt/postgres_key).
  # postgres_key was BROKEN: OpenSSL refused it with "unsupported", and both
  # secrets were exactly 1111 bytes, i.e. the certificate had been copied into
  # the key entry. It went unnoticed because `ssl` stayed false: postgres only
  # loads the key when SSL is enabled, so the first switch that turned it on
  # (07/12/2026 00:10) took the whole cluster down ("could not load private key
  # file ... unsupported" then start-limit-hit) with every service that depends
  # on it. The sops entries are left in secrets/common.yml but are no longer
  # declared: rewriting them needs the age key, while a self-signed pair only
  # has to be valid and stable.
  # Regenerated only when the current pair cannot be loaded or does not match,
  # so the certificate stays the same across switches and reboots.
  tlsDir = "${dirOf config.services.postgresql.dataDir}/tls";
  tlsScript = pkgs.writeShellScript "postgres-tls-selfsigned" ''
    set -eu
    dir=${lib.escapeShellArg tlsDir}
    key="$dir/server.key"
    crt="$dir/server.crt"
    ${pkgs.openssl}/bin/openssl version >/dev/null

    pair_ok() {
      [ -s "$key" ] && [ -s "$crt" ] || return 1
      ${pkgs.openssl}/bin/openssl pkey -in "$key" -noout 2>/dev/null || return 1
      [ "$(${pkgs.openssl}/bin/openssl pkey -in "$key" -pubout 2>/dev/null)" = \
        "$(${pkgs.openssl}/bin/openssl x509 -in "$crt" -pubout 2>/dev/null)" ] || return 1
    }

    # The certificate is public material: clients verify the server with it
    # (NODE_EXTRA_CA_CERTS, PGSSLROOTCERT), so the directory must be traversable
    # and the cert readable by every local user. The key stays 600, postgres
    # only. Re-applied on every start so a pre-existing pair picks the modes up.
    if [ -d "$dir" ]; then
      chmod 755 "$dir"
      [ -s "$crt" ] && chmod 644 "$crt"
    fi

    pair_ok && exit 0

    echo "postgres TLS: (re)generating a self-signed pair in $dir"
    mkdir -p "$dir"
    chmod 700 "$dir"
    umask 077
    ${pkgs.openssl}/bin/openssl req -x509 -newkey rsa:3072 -sha256 -days 3650 -nodes \
      -subj "/CN=postgres" \
      -addext "subjectAltName=DNS:localhost,DNS:postgres,IP:127.0.0.1,IP:::1" \
      -keyout "$key.tmp" -out "$crt.tmp"
    mv "$key.tmp" "$key"
    chmod 600 "$key"
    mv "$crt.tmp" "$crt"
    chmod 644 "$crt"
  '';
in

{
  imports = [ ./music.nix ];

  services.postgresql = {
    enable = true;
    # pgvector: vector store for hermes's mem0 memory
    # same major (17.11) -> simple restart, no dump/restore
    package = pkgs.postgresql_17.withPackages (ps: [ ps.pgvector ]);
    settings = {
      ssl_cert_file = "${tlsDir}/server.crt";
      ssl_key_file = "${tlsDir}/server.key";
      # TLS ON. The pair that used to come from sops was unusable: postgres
      # refused to start with `FATAL: could not load private key file
      # "/var/lib/postgresql/server.key": unsupported` — postgres_key held a
      # COPY OF THE CERTIFICATE (both entries 1111 bytes). It went unnoticed
      # because ssl had always been false, and the first switch that enabled it
      # (07/12/2026 00:10) took the whole cluster down. The pair is now
      # generated on the host by the ExecStartPre script below (self-signed,
      # RSA 3072, 10 years, SAN localhost/postgres/127.0.0.1/::1), which
      # regenerates it whenever OpenSSL cannot load it or the cert does not
      # match the key. verify-full is possible on the tailnet only if the SAN
      # list gains IP:100.64.0.3 (clients pin this cert as sslrootcert).
      ssl = true;
      # TLSv1.2 minimum, not 1.3: about thirty clients (containers, bundles of
      # unknown vintage) negotiate TLS on their own with sslmode=prefer and a
      # failed handshake would hang them. 3DES/DES/RC4/EXPORT are removed from
      # the cipher list instead, which is where the real weakness was.
      ssl_min_protocol_version = "TLSv1.2";
      ssl_ciphers = "HIGH:!aNULL:!eNULL:!EXPORT:!DES:!MD5:!PSK:!RC4:!3DES";
      # The default of 100 was REACHED on 14/11/2026 at 02h10 (103 connections):
      # winnie-ingest opens up to 55 short connections at peak and the
      # windmill role was denied its own ("remaining connection slots are
      # reserved for roles with the SUPERUSER attribute"). Any pool that can no
      # longer open a connection waits for its timeout, which translates
      # on the client side into requests that hang then fail: this is the
      # most credible mechanism of the Hermes backend freezes. 300 leaves
      # room for all the databases (about thirty instances) without notable
      # memory pressure on 62 GB.
      max_connections = 300;
      # Audit trail (and the instrument that caught the clients still talking
      # cleartext on loopback, 07/12/2026): every connection and disconnection
      # lands in the journal with the database, the user and the client address
      # ("[local]" for the unix socket, 127.0.0.1 for the TCP ones).
      log_connections = true;
      log_disconnections = true;
    };


    # ensureDatabases = [ "vaultwarden" ];

    ensureUsers = [
      {
        name = "root";
        ensureClauses = { superuser = true; login = true; };
        # Password setting via Nix is complex, usually handled manually or via socket auth
      }
    ];


    # Authentication (local and localhost)
    authentication = pkgs.lib.mkOverride 10 ''
      # type database  DBuser  auth-method
      #
      # Socket: peer. The effective `local all all peer` is the one added by
      # services/nextcloud/default.nix, which lands FIRST in the generated
      # pg_hba.conf and wins (first match wins). The `local all all trust` line
      # that used to sit here was dead: it made the file read as more permissive
      # than postgres actually was, so it is removed (07/12/2026).
      #
      # Loopback TCP: TLS is mandatory too, same rule as the tailnet. The
      # clients that cannot negotiate TLS yet keep a named cleartext exception,
      # one line per role so the list stays countable and visible:
      #   buildwatch / mnemo  tokio-postgres with NoTls (needs postgres-native-tls)
      #   rentscout           sqlx/tokio-postgres, no TLS connector in the image
      #   trek                k3s pod, secret still carries sslmode=disable
      #   wikijs_cmp          Wiki.js 3 image fails every query once ssl: true
      #   capybara            k3s pod (Rust, tokio-postgres NoTls), leaderboard only
      #   deckbridge          k3s pod (Rust, tokio-postgres NoTls), Deck <-> kanban
      #   syncserver          k3s pod (syncstorage-rs, Diesel rejects ssl* DSN
      #                      params), tokenserver+storage, own database
      # reactive-resume keeps its own `host` rule further up the file (its DSN
      # carries no sslmode, so it is cleartext too) and is the fifth exception.
      # Everything else on 127.0.0.1 must negotiate TLS or be refused. Sockets
      # (`local`) are untouched: they are host IPC, not network.
      host  buildwatch  buildwatch  127.0.0.1/32 trust
      host  mnemo       mnemo       127.0.0.1/32 trust
      host  rentscout   rentscout   127.0.0.1/32 trust
      host  trek        trek        127.0.0.1/32 trust
      host  wikijs_cmp  wikijs_cmp  127.0.0.1/32 trust
      host  presence    presence    127.0.0.1/32 trust
      host  capybara    capybara    127.0.0.1/32 trust
      # deckbridge (repo /home/marc/git/deckbridge): Rust pod with hostNetwork,
      # tokio-postgres NoTls, its own database. Same shape as capybara.
      host  deckbridge  deckbridge  127.0.0.1/32 trust
      # Personal Vault (services/personal-vault): the pod runs with hostNetwork
      # and reaches Postgres on 127.0.0.1 with no password, like the other pods.
      host  personal_vault personal_vault 127.0.0.1/32 trust
      host  personal_vault personal_vault ::1/128 trust
      # syncserver (services/syncserver): k3s pod with hostNetwork, the Rust
      # driver rejects ssl* DSN parameters, so loopback cleartext trust like
      # the other NoTls pods. The role password stays set (scram-ready).
      host  syncserver syncserver 127.0.0.1/32 trust
      hostssl all all 127.0.0.1/32 trust
      hostssl all all ::1/128 trust

      # Windmill workers (deck, anywhere): only the `windmill` role on
      # the `windmill` database, only from the headscale tailnet, and with the
      # scram password (sops). Without this line, the worker fails with
      # "no pg_hba.conf entry for host 100.64.x.x" and stays in CrashLoop.
      #
      # This rule comes BEFORE the tailnet-wide rule below, so the role keeps
      # authenticating with its password instead of falling through to trust.
      # `hostssl`, not `host`: the windmill image negotiates TLS on its own
      # (24/24 connections in pg_stat_ssl with ssl=t) and dbUrl asks for
      # sslmode=require, so a worker that cannot do TLS fails loudly instead of
      # falling back to plaintext.
      hostssl windmill windmill 100.64.0.0/10 scram-sha-256

      # Tailnet (WireGuard, 100.64.0.0/10): every role, every database, no
      # password - the mesh node key is the authentication, marc's decision of
      # 07/12/2026 ("all connections from localhost and the tailnet, nothing
      # from wifi"). TLS is REQUIRED (`hostssl`): the tailnet must never carry
      # a cleartext postgres session, and a client that cannot negotiate TLS is
      # refused instead of silently downgrading.
      #
      # Not matched on purpose, both end in "no pg_hba.conf entry":
      #   - 192.168.1.0/24 (wifi/LAN), the firewall already drops 5432 there;
      #   - 10.100.0.0/24 (wg1, the VPS hub-spoke link).
      hostssl all all 100.64.0.0/10 trust
    '';

    # # Initial SQL script to create users and rights
    # initialScript = pkgs.writeText "init.sql" ''
    #   CREATE USER root WITH LOGIN PASSWORD 'rootpassword' SUPERUSER;
    #
    #   -- Nextcloud
    #   CREATE USER nextcloud WITH LOGIN PASSWORD 'nextcloudpassword';
    #   GRANT ALL PRIVILEGES ON DATABASE nextcloud TO nextcloud;
  };

  services.postgresqlBackup = {
    enable = true;
    # mkDefault: this is tower's path (/root is traversable by the backup
    # units). anywhere has a 46 G disk and a postgres that cannot walk /root
    # (0700), so it overrides it with /var/backup/postgresql in
    # profiles/anywhere/cloud.nix. A host-specific path must not be forced here.
    location = lib.mkDefault "/root/backup/nextcloud";
    databases = [ "nextcloud" ];
    # time to start backup in systemd.time format
    startAt = "*-*-* 5:00:00";
  };

  # WAL recovery = long start. On 17/11/2026 tower restarted without a clean
  # shutdown; postgres replayed its WAL for more than 120 s, systemd killed it at
  # the default TimeoutStartSec, and EVERYTHING depending on it fell into
  # "dependency failed" without ever being restarted: matrix 503 for 5 h,
  # immich and attic with it. 15 min covers a large recovery on this ZFS disk
  # without masking a real hang (postgres logs its progress).
  systemd.services.postgresql.serviceConfig.TimeoutStartSec = "15min";

  # Containers (wikijs, shlink, paperclip) verify the server with the certificate
  # and cannot read $tlsDir: its parent /var/lib/postgresql is 0700 postgres. They
  # mount /etc/postgresql-tls instead, so the cert is published there, as root,
  # OUTSIDE postgres's sandbox: postgresql.service runs with ProtectSystem=strict
  # and the copy inside it died with
  # "install: cannot create directory '/etc/postgresql-tls': Read-only file system"
  # (measured 07/12/2026 03:50, postgres never started, wikijs 502).
  systemd.tmpfiles.rules = [ "d /etc/postgresql-tls 0755 root root -" ];

  systemd.services.postgres-publish-cert = {
    description = "Publish the postgres TLS certificate for containers";
    wantedBy = [ "multi-user.target" ];
    requires = [ "postgresql.service" ];
    after = [ "postgresql.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -eu
      for attempt in 1 2 3 4 5; do
        if [ -s ${tlsDir}/server.crt ]; then
          ${pkgs.coreutils}/bin/install -D -m 644 ${tlsDir}/server.crt /etc/postgresql-tls/server.crt
          exit 0
        fi
        sleep 2
      done
      echo "postgres-publish-cert: ${tlsDir}/server.crt never appeared" >&2
      exit 1
    '';
  };

  # Generate (or repair) the TLS pair right before postgres starts, and never
  # leave a pair that OpenSSL cannot load: that is exactly what kept the cluster
  # down for 12 h on 07/12/2026. postgresql.service is the only consumer, it
  # runs as postgres and /var/lib/postgresql is its StateDirectory, so the
  # script needs no privilege.
  systemd.services.postgresql.serviceConfig.ExecStartPre = lib.mkAfter [ (toString tlsScript) ];
}

