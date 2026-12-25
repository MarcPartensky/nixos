# capi desktop: one window over https://capi.intra.marcpartensky.com, the
# tailnet twin of capi.marcpartensky.com (modules/intra-hosts.nix: `capi`).
#
# Same Tauri app as on the Mac (profiles/macos/capi). Source and rationale:
# modules/shared/capi-desktop.
{pkgs, ...}: {
  environment.systemPackages = [
    (pkgs.callPackage ../../shared/capi-desktop/package.nix {})
  ];
}
