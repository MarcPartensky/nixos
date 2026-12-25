# Capi.app: desktop window over https://capi.intra.marcpartensky.com.
# Source: modules/shared/capi-desktop. Linux: modules/nixos/capi-desktop.
#
# Copied to /Applications like the other store apps: Spotlight and Launchpad
# ignore symlinks. A running Capi is left alone, the new version is used at its
# next start.
{pkgs, ...}: let
  capi = pkgs.callPackage ../../../modules/shared/capi-desktop/package.nix {};
in {
  system.activationScripts.postActivation.text = ''
    # --- Capi (desktop window over capi.intra) --------------------------------
    stamp=/Applications/.capi-nix-version
    want="${capi}"
    if [ "$(/bin/cat "$stamp" 2>/dev/null)" != "$want" ]; then
      /bin/rm -rf /Applications/Capi.app
      /bin/cp -R "${capi}/Applications/Capi.app" /Applications/
      /bin/chmod -R u+w /Applications/Capi.app
      # The build only signs the binary. Signing the bundle ties it to its
      # identifier, which macOS uses to remember the microphone permission.
      /usr/bin/codesign --force --sign - /Applications/Capi.app
      /bin/echo "$want" > "$stamp"
    fi
  '';
}
