# Device identity of the tablet, shared by the two flakes that build it:
#   * droid/flake.nix -> nixOnDroidConfigurations.tablet : PUBLIC, datap-less,
#     the on-device `just droid` path (relay + userspace tailscale only);
#   * ../../flake.nix  -> nixOnDroidConfigurations.tablet : adds the PRIVATE
#     datap server (nod-datap), built off-device with `just droid-tablet`.
# Keeping the ports in one place honours the header of droid/flake.nix: they
# MUST stay in sync with the permitlisten entries on rack.
#
# It also carries nod-power (wakelock + battery guard): the tablet is a server,
# so it must stay awake for datap/relay/tailscale. This has no private input,
# so BOTH flakes get it -- the public `just droid` path included.
{...}: {
  imports = [ ./power.nix ];

  nod-access = {
    relayPort = 2226;
    wsSshdPort = 2227;
    wsSocksPort = 1083;
    wsHttpPort = 1084;
    tailscaleUserspace = true;
  };

  nod-power.enable = true;
}
