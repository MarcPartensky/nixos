# services/pangolin-access: the Pangolin access board (role.marcpartensky.com).
#
# Deck-style admin UI: people are cards, roles are stacks, drag a card to move a
# person; a second page grants roles on every app by dragging a role onto it.
# Same data over MCP, so an agent can answer "who reaches what" and change it.
#
# The app is NOT built here and is not part of the system closure: it runs as a
# k3s pod on this node (Rust backend + static front, repo
# /home/marc/git/pangolin-access, deploy/pod.yaml, deployed by deploy/deploy.sh).
#
# Chain: Pangolin (role.marcpartensky.com, SSO on, role Admin only) -> newt
#          (site tower) -> 127.0.0.1:9178 (the pod, hostNetwork loopback).
# The port is never opened in the firewall: loopback + Pangolin only. With SSO on
# and only Admin attached, a Member is rejected by Pangolin before the request
# reaches the board.
#
# Why the resource is NOT in `services.newt.blueprint`: the blueprint cannot
# adopt an existing resource. It attempts a creation, gets "Resource already
# exists" and aborts the WHOLE blueprint silently (same pitfall as `typer`, see
# services/newt/default.nix). This resource was created by the integration API so
# it could be published without a rebuild, so it stays out of the blueprint. To
# move it into the blueprint later, delete it first (Pangolin > Resources, or
# `pangolin_delete_resource`) and only then add a proxy-resources entry here.
#
# Recreate recipe (measured on Pangolin 1.21.1, API https://api.marcpartensky.com/v1):
#   PUT  /org/marc/public-resource
#        {"name":"roles","subdomain":"role","domainId":"domain1","mode":"http"}
#   PUT  /resource/<id>/target
#        {"ip":"127.0.0.1","port":9178,"method":"http","siteId":1}
#   POST /public-resource-policy/<id>/access-control
#        {"sso":true,"userIds":[],"roleIds":[1],"skipToIdpId":null}
#   (the access-control call answers 404 "policy not found" but applies: verify
#    with GET /resource/<id>, field `sso`; Admin is attached to new resources.)
{
  config,
  lib,
  ...
}: let
  cfg = config.services.pangolinAccess;

  port = 9178;
in {
  options.services.pangolinAccess = {
    enable = lib.mkEnableOption "firewall guard for the Pangolin access board (k3s pod on this node)";
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !(lib.elem port config.networking.firewall.allowedTCPPorts);
        message = "pangolin-access: port ${toString port} must not be open in the firewall (loopback + Pangolin only).";
      }
    ];
  };
}
