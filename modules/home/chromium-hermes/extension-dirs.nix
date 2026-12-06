# Unpacked extension directories, built from pinned Chrome Web Store CRX blobs.
#
# Shared by the agent browser (core.nix, which prepends its theme) and by any
# other Chromium that must carry the same set: tower's Kasm browser uses it
# because its CDP profile is also the automation profile, so the same pinned
# directories are loaded with --load-extension instead of a managed policy.
#
# Every entry carries a versioned blob URL (see extensions.nix), so a build
# fetches the same bytes every time. crx2dir.py re-injects the CRX's own key
# into the manifest, which pins the extension ID (and so its storage) to the
# Web Store one instead of the store path.
{ pkgs, extensions }:
map (ext:
  pkgs.runCommand "chromium-ext-${ext.name}" {
    nativeBuildInputs = [ pkgs.python3 ];
    src = pkgs.fetchurl {
      inherit (ext) url hash;
      name = "${ext.name}-${ext.version}.crx";
    };
  } ''
    python3 ${./crx2dir.py} "$src" "$out" ${ext.id}
  '') extensions
