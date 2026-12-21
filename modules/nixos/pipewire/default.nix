{ pkgs, lib, inputs, ... }:
let
  unstable = inputs.pwfix.legacyPackages.${pkgs.stdenv.hostPlatform.system};
in
{
  # services.pulseaudio.enable = true;
  services.pipewire = {
    enable = true;
    # PW 1.6.6 / WP 0.5.14 (nixos-26.05) register /Profile/HFPHF without
    # org.bluez.Profile1.NewConnection: outbound HFP connects fail with
    # UnknownMethod and no SCO nodes ever appear. Fixed in PW 1.6.12 /
    # WP 0.5.21 (nixos-unstable), verified live on tower 2026-12-17.
    # mkDefault: a host-specific definition must win. On the Steam Deck
    # jovian pins pipewire-jupiter / wireplumber-jupiter (Valve audio DSP),
    # which collided with this plain assignment and broke the deck eval.
    package = lib.mkDefault unstable.pipewire;
    pulse.enable = true;
    alsa.enable = true;
    wireplumber.enable = true;
    wireplumber.package = lib.mkDefault unstable.wireplumber;
  };
}
