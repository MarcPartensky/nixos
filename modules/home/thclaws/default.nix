# thClaws desktop: the application layer of thClaws on Linux, the port of the
# macOS shell (/Users/marc/git/thclaws-mac: AppKit + WKWebView pointed at the
# served instance, palette injected with a WKUserScript).
#
# Two things this module is NOT:
#   - it is not the engine: the long-lived one is the systemd unit `thclaws`
#     (services/thclaws/default.nix, `--serve` behind nginx), the same one the
#     Mac drives over https://thclaws/;
#   - it is not a second install of the binary: `pkgs.thclaws` is already in the
#     system profile (profiles/common/packages.nix); launching it bare would
#     start another engine as marc, with its own project and keys.
#
# So the app is a WebKitGTK window on the served URL, with the same window size,
# canvas and palette as the Mac. theme.css is the Mac's themeCSS, verbatim:
# keep the two in sync by hand.
{
  lib,
  config,
  pkgs,
  ...
}:
let
  cfg = config.my.thclawsDesktop;

  # Typelibs the shell needs at import time. wrapGAppsHook3 in this nixpkgs only
  # wires GIO/GDK_PIXBUF/XDG_DATA_DIRS (checked on the generated wrapper), so the
  # GI path is explicit. WebKit2 drags in the whole font/cairo stack, and each
  # namespace lands in its own package.
  # `.out` everywhere: pango and glib default to their `bin` output in this
  # nixpkgs, and the bin output carries no typelib (that is what made Pango
  # unresolvable on the first build).
  giTypelibPath = lib.makeSearchPath "lib/girepository-1.0" [
    pkgs.atk.out
    pkgs.cairo.out
    pkgs.fontconfig.out
    pkgs.freetype.out
    pkgs.gdk-pixbuf.out
    pkgs.glib.out
    pkgs.gobject-introspection
    pkgs.gtk3.out
    pkgs.harfbuzz.out
    pkgs.libsoup_3.out
    pkgs.pango.out
    pkgs.webkitgtk_4_1.out
  ];

  # Same brand mark as the webapp sidebar: the package ships no icon, and the
  # published file is 2048x2048 / 1.4 MB, useless at that size in the store.
  icon = pkgs.runCommand "thclaws-icon" { nativeBuildInputs = [ pkgs.imagemagick ]; } ''
    mkdir -p $out/share/icons/hicolor/512x512/apps
    magick ${pkgs.fetchurl {
      url = "https://thclaws.ai/assets/logo-line-art.png";
      sha256 = "sha256-FyVEQwEaxHTP+q7TjfjlI3lTP+LOIoWvCm8tPcUzlTs=";
    }} -resize 512x512 $out/share/icons/hicolor/512x512/apps/thclaws.png
  '';

  shell = pkgs.stdenv.mkDerivation {
    pname = "thclaws-shell";
    version = "1.0.0";
    dontUnpack = true;
    nativeBuildInputs = [
      pkgs.makeWrapper
      pkgs.wrapGAppsHook3
    ];
    buildInputs = [
      pkgs.gtk3
      pkgs.webkitgtk_4_1
      pkgs.python3
    ];
    installPhase = ''
      runHook preInstall
      install -Dm644 ${./shell.py} $out/share/thclaws-shell/shell.py
      mkdir -p $out/bin
      # Our wrapper first (python env), the gapps hook wraps it afterwards for
      # GIO/GDK_PIXBUF/XDG_DATA_DIRS: the hook only honours makeWrapperArgs in
      # newer nixpkgs, and this one ignores them.
      makeWrapper ${pkgs.python3.interpreter} $out/bin/thclaws-shell \
        --add-flags "$out/share/thclaws-shell/shell.py" \
        --prefix PYTHONPATH : "${pkgs.python3.pkgs.pygobject3}/${pkgs.python3.sitePackages}" \
        --prefix GI_TYPELIB_PATH : "${giTypelibPath}" \
        --set THCLAWS_APP_URL "${cfg.url}" \
        --set THCLAWS_THEME_CSS "${./theme.css}"
      runHook postInstall
    '';
  };
in
{
  options.my.thclawsDesktop = {
    enable = lib.mkEnableOption "the thClaws desktop shell (WebKitGTK window on the served instance)";

    url = lib.mkOption {
      type = lib.types.str;
      default = "http://127.0.0.1:8453/";
      description = ''
        Served instance to render. Default is tower's own nginx vhost: the same
        document as https://thclaws.marcpartensky.com, theme included, without
        the Pangolin round trip. The Mac uses https://thclaws/ for the same pod.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [
      icon
      shell
    ];

    # Desktop file id == Gtk.Application app_id, which is what Wayland matches
    # against a window (same id as the macOS bundle).
    xdg.desktopEntries."com.marcpartensky.thclaws" = {
      name = "thClaws";
      genericName = "thClaws AI agent workspace";
      comment = "thClaws agent workspace (window on the served instance)";
      exec = "${shell}/bin/thclaws-shell";
      icon = "thclaws";
      terminal = false;
      categories = [
        "Development"
        "Utility"
      ];
    };
  };
}
