# Two Claude Desktop apps, one per account, usable side by side:
#   * "Claude"   the stock app (./package.nix), coral;
#   * "Claude 2" the same build with its own profile, icon and app_id
#     (./claude-2.nix), indigo.
# niri draws a border of the matching colour around each one
# (modules/home/niri). macOS counterpart: profiles/macos/claude-2.
{ pkgs, lib, ... }:
let
  claudeDesktop = import ./package.nix { inherit pkgs lib; };
  claudeDesktop2 = import ./claude-2.nix { inherit pkgs claudeDesktop; };
in
{
  environment.systemPackages = [
    claudeDesktop
    claudeDesktop2
  ];
}
