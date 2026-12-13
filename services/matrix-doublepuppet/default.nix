# services/matrix-doublepuppet/default.nix
# Double puppeting for every mautrix bridge of the house.
#
# Symptom it fixes: a message marc sends from the NATIVE app (WhatsApp,
# Instagram, Messenger, Signal, LinkedIn) comes back into the portal as a
# message from the GHOST of his own network account, i.e. from another Matrix
# user, so Element/Lightning on Android notify him for his own message.
#
# Fix: give the bridges an appservice they can log in with, so they write those
# echoes as @marc. The homeserver then sees an event from the account the
# client is connected as and pushes no notification.
# Docs: https://docs.mau.fi/bridges/general/double-puppeting.html
#
# The registration is ONE file shared by all the bridges (a single appservice
# covers every local user through a non-exclusive namespace). Its url is null
# on purpose: the homeserver must not push anything to it.
{
  config,
  pkgs,
  lib,
  ...
}: let
  dataDir = "/var/lib/matrix-doublepuppet";
  tokenFile = "${dataDir}/as_token.txt";
  hsTokenFile = "${dataDir}/hs_token.txt";
  registrationFile = "${dataDir}/registration.yaml";
  registrationUnit = "matrix-doublepuppet-registration.service";
  domain = config.services.matrix-synapse.settings.server_name;

  # Every bridge that runs envsubst on a config referencing
  # $DOUBLE_PUPPET_AS_TOKEN reads its own copy of the token from
  # <dataDir>/double_puppet_token.txt.
  bridgeUnits = [
    "mautrix-whatsapp"
    "mautrix-signal"
    "mautrix-meta-instagram"
    "mautrix-meta-messenger"
    "mautrix-linkedin"
  ];

  # Units whose script runs envsubst on a config referencing the token. For the
  # meta instances the config is written by the -registration unit, not by the
  # bridge itself (ordering them only through their bridge loses the race: they
  # fail with "missing .../double_puppet_token.txt").
  tokenConsumers =
    bridgeUnits
    ++ [
      "mautrix-meta-instagram-registration"
      "mautrix-meta-messenger-registration"
    ];

  # The copy is owned by the bridge user: the mautrix units run with
  # PrivateUsers=true, where any other owner (root, another uid) is unmapped and
  # therefore unreadable by ExecStartPre.
  mkBridgeToken = unit: let
    svc = config.systemd.services.${unit}.serviceConfig;
    user = toString svc.User;
    group = toString svc.Group;
    dir = toString svc.WorkingDirectory;
  in ''
    [ -d '${dir}' ] || install -d -o ${user} -g ${group} -m 0700 '${dir}'
    install -o ${user} -g ${group} -m 0400 ${tokenFile} '${dir}/double_puppet_token.txt'
  '';
in {
  systemd.services =
    lib.genAttrs tokenConsumers (unit: {
      # A unit restarted on its own (systemctl restart
      # mautrix-meta-instagram-registration) must wait for the token instead of
      # failing on a missing file.
      wants = [registrationUnit];
      after = [registrationUnit];
    })
    // {
      # The homeserver can only start once the file it reads exists.
      matrix-synapse = {
        wants = [registrationUnit];
        after = [registrationUnit];
      };

      matrix-doublepuppet-registration = {
        description = "Double puppeting appservice registration shared by the mautrix bridges";
        wantedBy = ["multi-user.target"];
        # synapse reads app_service_config_files at startup, and every unit that
        # regenerates a bridge config embeds the token.
        before = ["matrix-synapse.service"] ++ map (u: "${u}.service") tokenConsumers;
        path = [pkgs.openssl pkgs.coreutils];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          UMask = "0077";
        };
        script = ''
          set -euo pipefail

          # Stable tokens, outside the nix store: regenerating them would make
          # the running appservice known to synapse with another secret, so a
          # rotation implies restarting the homeserver AND every bridge.
          mkdir -p ${dataDir}
          if [ ! -s ${tokenFile} ]; then
            openssl rand -hex 32 > ${tokenFile}
          fi
          if [ ! -s ${hsTokenFile} ]; then
            openssl rand -hex 32 > ${hsTokenFile}
          fi

          {
            echo 'id: doublepuppet'
            # null url: this appservice exists only so that the bridges can log
            # in as their user, the homeserver must not push anything to it.
            echo 'url:'
            echo "as_token: $(cat ${tokenFile})"
            echo "hs_token: $(cat ${hsTokenFile})"
            echo 'sender_localpart: mrrp'
            echo 'rate_limited: false'
            echo 'namespaces:'
            echo '  users:'
            echo "    - regex: '@.*:${domain}'"
            echo '      exclusive: false'
          } > ${registrationFile}

          chown root:matrix-synapse ${dataDir} ${registrationFile}
          chmod 0750 ${dataDir}
          chmod 0600 ${tokenFile} ${hsTokenFile}
          chmod 0640 ${registrationFile}

          ${lib.concatMapStrings mkBridgeToken bridgeUnits}
        '';
      };
    };

  # mkAfter: the bridge modules (and ./matrix-linkedin) also append their own
  # registration to this list.
  services.matrix-synapse.settings.app_service_config_files = lib.mkAfter [registrationFile];
}
