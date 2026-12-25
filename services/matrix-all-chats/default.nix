# services/matrix-all-chats/default.nix
# One list of every conversation, whatever the network, latest message first.
#
# Mactrix has no such view: its Home only shows the rooms outside any space, and
# every bridge files its rooms in its own space. It also splits each list into
# Favorites / Directs / Rooms, each sorted by activity.
#
# So, for marc: every joined room is also a child of his "main" space, and
# m.direct is kept empty, which leaves the favorites and then a single list. The
# bridge spaces are untouched. The bridges mark each new private chat as direct
# (matrix.sync_direct_chat_list), and so do clients accepting an invite, hence
# the timer rather than a setting in each bridge.
#
# Access: the double puppeting appservice token (cf. ../matrix-doublepuppet),
# used here only as marc.
{
  config,
  pkgs,
  ...
}: let
  domain = config.services.matrix-synapse.settings.server_name;
  user = "@marc:${domain}";
  space = "!hCyFOSYLoPhPBXIECI:${domain}"; # "main"
in {
  systemd.services.matrix-all-chats = {
    description = "Single list of marc's Matrix conversations";
    after = ["matrix-synapse.service" "matrix-doublepuppet-registration.service"];
    serviceConfig = {
      Type = "oneshot";
      DynamicUser = true;
      LoadCredential = "token:/var/lib/matrix-doublepuppet/as_token.txt";
      ExecStart = "${pkgs.python3}/bin/python3 ${./all-chats.py} ${user} ${space}";
      TimeoutStartSec = 600;
    };
  };

  systemd.timers.matrix-all-chats = {
    wantedBy = ["timers.target"];
    timerConfig = {
      OnBootSec = "3min";
      OnUnitInactiveSec = "2min";
    };
  };
}
