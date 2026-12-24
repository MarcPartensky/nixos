# capi on the laptop: a desktop window over https://capi.intra.marcpartensky.com,
# the tailnet twin of capi.marcpartensky.com (modules/intra-hosts.nix: `capi`).
#
# "Style Electron, bien plus optimise": Electron ships a whole Chromium per app;
# Tauri would be a Rust compile plus a WebKitGTK roulette for capi's SSO ladder
# and its `window.open` tiles. Here the engine is the system WebKitGTK 4.1
# (already in the laptop closure for other apps), the shell is one Python file
# with no compilation, so the install adds ~0 closure and `nix build` is instant.
# One process, one window, official icon, data in ~/.local/share/capi (WebKit's
# own storage: cookies, cache), never in the read-only store.
#
# Navigation: the capi origin and every *.intra.marcpartensky.com door it opens
# (tiles in `window.open`, SSO redirects) stay in this window, in internal
# tabs; a user click that leaves the tailnet goes to the system browser.
{ pkgs, lib, ... }:
let
  url = "https://capi.intra.marcpartensky.com/";

  capiDesktop = pkgs.stdenvNoCC.mkDerivation {
    pname = "capi-desktop";
    version = "0.1.0";
    src = pkgs.lib.cleanSource ./.;

    nativeBuildInputs = [ pkgs.makeWrapper ];

    dontBuild = true;

    # WebKitGTK does TLS through libsoup's backend: without souphttps (in
    # libsoup_3's girepository dir) and glib-networking's TLS provider
    # (GIO_EXTRA_MODULES) every https load dies with "TLS support is not
    # available" even though curl on the same host answers 200.
    installPhase = ''
      runHook preInstall
      install -Dm755 capi.py $out/bin/capi.py
      install -Dm644 capi.png $out/share/icons/hicolor/512x512/apps/capi.png
      # GI typelibs are not on python3's default search path in the store, and
      # the WebKit/GTK shared libraries are not in python3's RPATH: both paths
      # go in the wrapper or `gi.require_version("WebKit2", "4.1")` dies at
      # startup on a machine that has never run this derivation. The typelib
      # path must carry the whole girepository closure (Pango, Atk, cairo,
      # HarfBuzz...), not only Gtk/WebKit2: Gtk's typelib requires Pango 1.0.
      makeWrapper ${pkgs.python3}/bin/python3 $out/bin/capi \
        --add-flags $out/bin/capi.py \
        --prefix PYTHONPATH : "${pkgs.python3Packages.pygobject3}/${pkgs.python3.sitePackages}" \
        --set GI_TYPELIB_PATH "${lib.concatStringsSep ":" (map (p: "${p}/lib/girepository-1.0") [ pkgs.gtk3 pkgs.webkitgtk_4_1 pkgs.gobject-introspection pkgs.pango.out pkgs.atk.out pkgs.cairo.out pkgs.harfbuzz.out pkgs.gdk-pixbuf.out pkgs.glib.out pkgs.libsoup_3.out pkgs.xorg.libX11 pkgs.xorg.libXdamage pkgs.xorg.libXcomposite ])}" \
        --set GIO_EXTRA_MODULES "${pkgs.glib-networking}/lib/gio/modules" \
        --prefix LD_LIBRARY_PATH : "${pkgs.lib.makeLibraryPath [ pkgs.gtk3 pkgs.webkitgtk_4_1 pkgs.pango.out pkgs.atk.out pkgs.cairo.out pkgs.harfbuzz.out pkgs.gdk-pixbuf.out pkgs.glib.out pkgs.libsoup_3.out ]}" \
        --set CAPI_URL "${url}"
      # The .desktop entry lives next to the binary so `capi` in a terminal and
      # the launcher icon are the same application.
      install -Dm644 /dev/stdin $out/share/applications/capi.desktop <<'EOF'
      [Desktop Entry]
      Type=Application
      Name=capi
      GenericName=Capi shell
      Comment=Shell of Marc's web apps (capi.intra.marcpartensky.com)
      Exec=capi
      Icon=capi
      Terminal=false
      Categories=Network;WebBrowser;
      StartupWMClass=com.marcpartensky.capi
      EOF
      runHook postInstall
    '';

    meta = {
      description = "capi: desktop window over capi.intra.marcpartensky.com (GTK + WebKitGTK)";
      mainProgram = "capi";
    };
  };
in
{
  environment.systemPackages = [ capiDesktop ];
}
