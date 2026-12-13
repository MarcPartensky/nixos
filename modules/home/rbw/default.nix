{ pkgs, ...} :
let
  # Short name served by tower's internal proxy (modules/intra-hosts.nix); rbw
  # uses the system trust store, which carries the internal CA root on every
  # machine of the fleet (modules/nixos/intra-ca-trust.nix).
  vault_url = "https://vault";
in
{
  programs.rbw = {
    enable = true;
    settings = {
      email = "marc@marcpartensky.com";
      lock_timeout = 300;
      base_url = "${vault_url}";
      identity_url = "${vault_url}";
      # pinentry = pkgs.pinentry-gnome3;
    };
  };
}
