# services/aster/default.nix
# Aster (openally.ai, npm package `aster-mcp`): MCP bridge that gives an AI
# client hands on an Android phone (screenshots, UI automation, taps and
# typing, SMS, calls, camera, files).
#
# Topology: the Node server runs here on tower as `hermes`, the Aster APK on
# the phone opens a WebSocket to it, and Hermes speaks MCP to the same process
# over loopback:
#   5987  WebSocket  <- the phone. Reached over the tailnet only (tailscale0 is
#                       a trusted interface, so no LAN firewall port is opened).
#   5988  MCP/HTTP   <- Hermes, http://127.0.0.1:5988/mcp
#   5989  dashboard  <- browser, over the tailnet (device approval, tool logs)
#
# The upstream API has NO authentication yet (their own BACKLOG), so this must
# never be published through Pangolin: tailnet only.
#
# What nix owns: the systemd unit and the Hermes MCP entry.
# What nix does NOT own: /var/lib/hermes/aster, i.e. the npm tree of
# aster-mcp (not in nixpkgs; installed by hand, Node 22, better-sqlite3 ships a
# prebuilt binary so nothing compiles on tower) and aster.db, the device and
# approval state that the server rewrites.
{ lib, pkgs, ... }: let
  port = 5988;
  stateDir = "/var/lib/hermes/aster";
  node = pkgs.nodejs_22;
in {
  systemd.services.aster = {
    description = "Aster MCP bridge (Android device control for Hermes)";
    wantedBy = ["multi-user.target"];
    wants = ["network-online.target"];
    after = ["network-online.target"];
    # The CLI spawns `node` and `tailscale` by name (dashboard child process,
    # Tailscale Serve setup): the unit PATH must carry the nodejs store path,
    # otherwise the dashboard dies with "spawn node ENOENT".
    environment.PATH = lib.mkForce "${node}/bin:/run/current-system/sw/bin:${pkgs.coreutils}/bin";
    # Runs as hermes so that HOME=/var/lib/hermes: the CLI keeps its log and pid
    # file under ~/.aster.
    serviceConfig = {
      User = "hermes";
      Group = "hermes";
      WorkingDirectory = stateDir;
      ExecStart = "${node}/bin/node ${stateDir}/node_modules/aster-mcp/dist/bin/aster.js start --foreground --db ${stateDir}/aster.db";
      Restart = "always";
      RestartSec = 5;
    };
  };

  services.hermes-agent.mcpServers.aster = {
    url = "http://127.0.0.1:${toString port}/mcp";
    timeout = 300;
  };
}
