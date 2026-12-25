# Claude Desktop (the consumer app, /Applications/Claude.app on macOS) on
# NixOS, from Anthropic's official Linux .deb. There is no nixpkgs package
# and no upstream Nix build, so this is a prebuilt binary repack like the
# thclaws package: autoPatchelfHook rewrites the Electron binary's RPATH
# against store libraries, the .deb's own .desktop entry and icons are kept.
#
# Bump: take the newest stanza of
#   https://downloads.claude.ai/claude-desktop/apt/stable/dists/stable/main/binary-amd64/Packages
# (Filename + SHA256 are published there), update version/url/hash below,
# then `nix hash file --type sha256 --sri <deb>` must match.
{ pkgs, lib }:
let
  version = "19.56994.1";

  # Libraries Chromium dlopens, so autoPatchelfHook cannot see them:
  #   * libglvnd  (libEGL.so.1): without it, it renders on the CPU;
  #   * libsecret (libsecret-1.so.0): without it, the keyring is out of reach
  #     and the sign-in is lost each time the app quits.
  runtimeLibs = lib.makeLibraryPath [
    pkgs.libglvnd
    pkgs.libsecret
  ];
in
pkgs.stdenv.mkDerivation {
  pname = "claude-desktop";
  inherit version;

  src = pkgs.fetchurl {
    url = "https://downloads.claude.ai/claude-desktop/apt/stable/pool/main/c/claude-desktop/claude-desktop_${version}_amd64.deb";
    hash = "sha256-biHfmGlmntU1hb8sbRbouNjwel6ybSWfK9OySQ/oh7A=";
  };

  nativeBuildInputs = with pkgs; [
    autoPatchelfHook
    binutils
    makeWrapper
  ];

  buildInputs = with pkgs; [
    alsa-lib
    at-spi2-atk
    at-spi2-core
    cairo
    cups
    dbus
    expat
    ffmpeg
    glib
    gtk3
    libdrm
    libgbm
    libx11
    libxcb
    libxcomposite
    libxdamage
    libxext
    libxfixes
    libxkbcommon
    libxrandr
    libcap_ng
    libseccomp
    nspr
    nss
    pango
    pipewire
    stdenv.cc.cc.lib
    systemd
    xdg-utils
  ];

  # Chromium's sandbox needs an unprivileged helper; in the store the
  # setuid bit would be meaningless, so the wrapper passes
  # --no-sandbox (Electron unpackaged apps do this everywhere on NixOS).
  dontStrip = true;
  # dpkg-deb extracts with tar, which dies trying to restore the setuid
  # bit of chrome-sandbox in the sandbox (no such privilege). Pull the
  # data.tar.xz member out of the ar archive by hand and let tar skip
  # the mode/owner restore.
  unpackPhase = ''
    runHook preUnpack
    ar x $src data.tar.xz
    tar -xJf data.tar.xz --no-same-permissions --no-same-owner
    runHook postUnpack
  '';
  installPhase = ''
    runHook preInstall
    mkdir -p $out/lib/claude-desktop $out/bin $out/share/applications $out/share/icons
    cp -a usr/lib/claude-desktop/. $out/lib/claude-desktop/
    cp -a usr/share/applications/com.anthropic.Claude.desktop $out/share/applications/
    cp -a usr/share/icons/. $out/share/icons/
    cp -a usr/share/pixmaps $out/share/pixmaps 2>/dev/null || true

    # --password-store: Chromium picks the keyring from the desktop's name and
    # does not know niri, so it would fall back to basic_text (no encryption).
    makeWrapper $out/lib/claude-desktop/claude-desktop $out/bin/claude-desktop \
      --add-flags "--no-sandbox" \
      --add-flags "--password-store=gnome-libsecret" \
      --prefix XDG_DATA_DIRS : "${pkgs.xdg-utils}/share:${pkgs.gtk3}/share" \
      --prefix LD_LIBRARY_PATH : "${runtimeLibs}" \
      --set-default CHROME_DESKTOP "com.anthropic.Claude.desktop"
    runHook postInstall
  '';

  # Reused by ./claude-2.nix.
  passthru = { inherit runtimeLibs; };

  meta = {
    description = "Claude Desktop application for Claude.ai (official Linux build, repacked for NixOS)";
    homepage = "https://claude.ai";
    license = lib.licenses.unfree;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
    mainProgram = "claude-desktop";
  };
}
