# Device identity of the tablet, shared by the two flakes that build it:
#   * droid/flake.nix -> nixOnDroidConfigurations.tablet : PUBLIC, datap-less,
#     the on-device `just droid` path;
#   * ../../flake.nix  -> nixOnDroidConfigurations.tablet : adds the PRIVATE
#     datap server (nod-datap), built off-device with `just droid-tablet`.
# Everything that makes this tablet THIS tablet lives here so both outputs agree:
#   * relay ports (MUST stay in sync with the permitlisten entries on rack --
#     see the header of droid/flake.nix and the nod-access module);
#   * userspace tailscaled (no TUN on Android), real root over ssh, the
#     auto-rotation fix and the declared Android apps (root-ssh.nix /
#     android-apps.nix, moved here from droid/flake.nix);
#   * NOT the home screen and its app list: private, they come from the
#     `tablet-home` input of the system flake, so only that output has them;
#   * nod-power (wakelock + battery guard): the tablet is a server, so it must
#     stay awake for datap/relay/tailscale;
#   * user.uid / user.gid: PINNED to the device's real values. An on-device
#     build detects them, but this config is ALSO built OFF-DEVICE (the system
#     flake, `just droid-tablet`), where nix-on-droid defaults to 1000:100 --
#     wrong for this tablet, and with the wrong uid sshd accepts the key then
#     drops every session. This LineageOS tablet's Nix-on-Droid user is
#     10173:10173.
{...}: {
  imports = [ ./power.nix ];

  # Real on-device uid/gid, required for the OFF-DEVICE build to match (see note
  # above). Do not drop these: 1000:100 silently breaks sshd sessions.
  user.uid = 10173;
  user.gid = 10173;

  nod-access = {
    relayPort = 2226;
    wsSshdPort = 2227;
    wsSocksPort = 1083;
    wsHttpPort = 1084;
    tailscaleUserspace = true;
    prootSftp = true;

    # Rooted LineageOS: `ssh root@tablet` (see root-ssh.nix).
    rootSshd = true;
    # Auto-rotation is a quarter turn off on this tablet without it.
    earlyBootScript = ./tablet-sensors.sh;
    rootAuthorizedKeys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMdX5m7b8xWL/9ZUeFRxahB4YY0v2rAV5CCFv8xTOlUh marc@Air-de-Marc"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAkrh5qlOm1ywCaAHzZujK9G4S5ivoUt0lmqU1j+ktUb marc@tower"
    ];
    # Installed by the root service (see android-apps.nix).
    androidApps = [
      {
        # Mesh client for the Android apps: the tailscaled above only serves
        # Nix-on-Droid. Stay on the tailnet's 1.98 branch (see tsPkg in
        # hermes-access.nix); there is no 1.98.10 for Android.
        package = "com.tailscale.ipn";
        versionCode = 626; # 1.98.8
        url = "https://pkgs.tailscale.com/stable/tailscale-android-universal-1.98.8.apk";
        sha256 = "f28edfd184d1db3060d764a79c9aa24da4530951052fb1cf75c92bbc0adfc4b2";
      }
      {
        package = "com.aster";
        versionCode = 18; # 1.9.0
        url = "https://github.com/satyajiit/aster-mcp/releases/download/v1.9.0/app-release.apk";
        sha256 = "86f53620bbb765b4bbf4cada46a2055eeb2de7ede66f9779da7b9e319d9ec2c4";
      }
      {
        # From tower over the mesh, so only once Tailscale is connected. That
        # URL serves the latest build: after a new Capi release, a fresh install
        # needs its versionCode and sha256 (/api/apk).
        package = "com.marcpartensky.capi";
        versionCode = 29966475; # 18.0.0
        url = "https://capi.intra.marcpartensky.com/app/capi.apk";
        sha256 = "a4397c459ca9d8ed3672e7b1c4ed9732834bf15f136a326862f5623bf0172c0f";
      }
      # microG: free stand-in for Google Play services, for the apps that refuse
      # to start without them. LineageOS lets it pass for Google by itself, but
      # only when signed by microg.org. Take both files from the same release:
      # https://github.com/microg/GmsCore/releases
      # After a fresh install, open microG Settings > Self-Check to exempt it from
      # battery optimization; the Google account is added there by hand.
      {
        package = "com.google.android.gms";
        versionCode = 252432038; # 0.3.19
        url = "https://github.com/microg/GmsCore/releases/download/v0.3.19.252432/com.google.android.gms-252432038.apk";
        sha256 = "9538d04e2a9dec0d4bc6bf1fdc6f10fa1d538633b5c2bef828f4225ab3fe2390";
      }
      {
        # microG Companion, in the place of the Play Store (it is not a store).
        # Fails to install over Google's own: uninstall that one first.
        package = "com.android.vending";
        versionCode = 85222538; # 0.3.19
        url = "https://github.com/microg/GmsCore/releases/download/v0.3.19.252432/com.android.vending-85222538.apk";
        sha256 = "8d4cd000ea32321e6a26f5aa81781d38f9a245420a46061122564b7d284fc82e";
      }
    ];
  };

  nod-power.enable = true;
}
