# services/matrix-space-logos/default.nix
# Hosts the logos of the bridge spaces (Signal, Discord, WhatsApp, Instagram,
# Messenger) on OUR homeserver.
#
# The mautrix bridges create their space with a logo stored on maunium.net.
# Synapse cannot fetch it (502 since 22/09/2026: federation is not published,
# on purpose), so clients show an empty circle. Hardcoded in the Signal and
# WhatsApp binaries, hence a fix on the rooms rather than in each config.
#
# The unit walks the rooms of each bridge bot, and only where the avatar is
# still one of the maunium.net logos below, replaces it with a local upload. A
# logo chosen by hand is never touched. Idempotent; to run it again after
# connecting a new bridge: systemctl start matrix-space-logos
#
# Access: the double puppeting appservice token (cf. ../matrix-doublepuppet),
# which may act as any local user; here only as the bots that own the spaces,
# and as marc for the spaces listed in `unset`.
{
  config,
  pkgs,
  ...
}: let
  # bot localpart, logo id on maunium.net, icon name in Papirus
  logos = [
    ["signalbot" "wPJgTQbZOtpBFmDNkiNEMDUp" "signal-desktop"]
    ["discordbot" "nIdEykemnwdisvHbpxflpDlC" "discord"]
    ["whatsappbot" "NeXNQarUbrlYBiPCpprYsRqr" "whatsapp"]
    ["instagrambot" "JxjlbZUlCPULEeHZSwleUXQv" "instagram"]
    ["messengerbot" "ygtkteZsXnGJLJHRchUwYWak" "fbmessenger"]
  ];

  # Spaces that never had a logo: owner localpart, room id, icon name. Set only
  # while the space has no avatar at all.
  unset = [
    ["marc" "!hCyFOSYLoPhPBXIECI:matrix.marcpartensky.com" "main"]
  ];

  icons = pkgs.runCommand "matrix-space-logos" {nativeBuildInputs = [pkgs.librsvg];} ''
    mkdir -p $out
    for name in signal-desktop discord whatsapp instagram fbmessenger; do
      rsvg-convert -w 256 -h 256 \
        ${pkgs.papirus-icon-theme}/share/icons/Papirus/64x64/apps/$name.svg -o $out/$name.png
    done
    rsvg-convert -w 256 -h 256 ${./main.svg} -o $out/main.png
  '';

  settings = pkgs.writeText "matrix-space-logos.json" (builtins.toJSON {
    inherit logos unset;
    icons = "${icons}";
    domain = config.services.matrix-synapse.settings.server_name;
  });
in {
  systemd.services.matrix-space-logos = {
    description = "Local logos for the Matrix bridge spaces";
    wantedBy = ["multi-user.target"];
    after = ["matrix-synapse.service" "matrix-doublepuppet-registration.service"];
    wants = ["matrix-synapse.service"];
    serviceConfig = {
      Type = "oneshot";
      DynamicUser = true;
      LoadCredential = "token:/var/lib/matrix-doublepuppet/as_token.txt";
      ExecStart = "${pkgs.python3}/bin/python3 ${./space-logos.py} ${settings}";
      TimeoutStartSec = 300;
    };
  };
}
