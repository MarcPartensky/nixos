{
  pkgs,
  lib ? pkgs.lib,
}: let
  sdk = pkgs.apple-sdk;
  frameworks = "${sdk}/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk/System/Library/Frameworks";
in
  pkgs.stdenv.mkDerivation {
    pname = "hermes-touch-id";
    version = "1.0.0";
    src = ./.;

    # LocalAuthentication is not in nixpkgs' "legacy" frameworks: we compile
    # against the full SDK (pkgs.apple-sdk) provided by nixpkgs-darwin.
    # LocalAuthenticationEmbeddedUI carries LAAuthenticationView, the Touch ID
    # prompt rendered inside our own corner panel instead of the system alert.
    #
    # Two binaries:
    #   hermes-touch-id  the proof, run by the broker (root) over SSH from the store
    #   hermes-notify    posts the outcome banner through osascript. It used to be a
    #                    .app bundle for UNUserNotificationCenter, but macOS records
    #                    a permanent Denied for a bundle id that asks for permission
    #                    without a live UI, and an sshd-spawned helper always did:
    #                    no banner ever appeared (usernoted logged Denied every time).
    buildPhase = ''
      runHook preBuild
      $CC -fobjc-arc -O2 ''${NIX_CFLAGS_COMPILE:-} \
        -F${frameworks} \
        -framework Foundation -framework AppKit \
        -framework LocalAuthentication -framework LocalAuthenticationEmbeddedUI \
        hermes-touch-id.m -o hermes-touch-id
      $CC -fobjc-arc -O2 ''${NIX_CFLAGS_COMPILE:-} \
        -framework Foundation \
        hermes-notify.m -o hermes-notify
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      install -D -m 0755 hermes-touch-id $out/bin/hermes-touch-id
      install -D -m 0755 hermes-notify $out/bin/hermes-notify
      runHook postInstall
    '';

    doCheck = false;
    meta = {
      description = "Native biometric validation (Touch ID) for Hermes root approvals, with a corner panel and Notification Center banners";
      platforms = lib.platforms.darwin;
      mainProgram = "hermes-touch-id";
    };
  }
