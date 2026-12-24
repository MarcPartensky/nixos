# Playerr ships a self-contained .NET 8 single-file bundle as a release
# tarball (Playerr-Linux-x64.tar.gz). It is not in nixpkgs, so the upstream
# binary is packaged as-is. The bundle must stay byte-identical (see the
# nativeBuildInputs note below); the launcher only forces the dotnet
# globalisation invariant (no libicu in the store closure: the process
# aborts at startup without it, verified).
#
# The application is NOT copied into a writable tree: it resolves its config
# folder next to the executable first, then falls back to
# $XDG_CONFIG_HOME/Playerr/config (ConfigurationService), where it also keeps
# playerr.db. The systemd unit points XDG_CONFIG_HOME at the state directory,
# so the store stays read-only and the data survives rebuilds.
{
  lib,
  stdenv,
  fetchurl,
  makeWrapper,
  zlib,
}:

stdenv.mkDerivation (finalAttrs: {
  pname = "playerr";
  version = "0.4.8";

  src = fetchurl {
    url = "https://github.com/Maikboarder/Playerr/releases/download/v${finalAttrs.version}/Playerr-Linux-x64.tar.gz";
    sha256 = "sha256-EmFwQpH8ZM40b4xX3uonRGBN2DBcAcIf32mWU+1oi0w=";
  };

  # A .NET single-file bundle is NOT an ELF binary: its managed payload is
  # appended to the native host and located through offsets in the file.
  # autoPatchelfHook/stripping rewrite it and the bundle reads back as
  # corrupted ("Arithmetic overflow while reading bundle", verified), so
  # autoPatchelf is kept OFF the bundle itself. Only the loose native
  # collateral (Photino.Native.so, libe_sqlite3.so) needs RPATH entries, and
  # Playerr.Host is never run headless through Photino, so it is not loaded.
  nativeBuildInputs = [ makeWrapper ];

  buildInputs = [
    zlib
    stdenv.cc.cc.lib
  ];

  # The tarball ships the application under linux-x64/, plus macOS AppleDouble
  # sidecars (._*) created on the author's Mac: harmless, dropped here so the
  # store closure stays clean.
  unpackPhase = ''
    runHook preUnpack
    cp $src playerr.tar.gz
    tar xzf playerr.tar.gz
    rm -f linux-x64/._* linux-x64/_output/UI/._*
    runHook postUnpack
  '';

  # Keep the bundle byte-identical (see above): no strip, no patchelf.
  dontStrip = true;

  installPhase = ''
    runHook preInstall
    mkdir -p $out/libexec $out/bin
    cp -r linux-x64 $out/libexec/playerr
    chmod +x $out/libexec/playerr/Playerr.Host $out/libexec/playerr/Playerr
    makeWrapper $out/libexec/playerr/Playerr.Host $out/bin/playerr \
      --set DOTNET_SYSTEM_GLOBALIZATION_INVARIANT 1
    # ContentRootPath is the executable directory (AppContext.BaseDirectory),
    # so the working directory does not matter.
    runHook postInstall
  '';

  meta = {
    description = "Self-hosted game library manager and PVR, inspired by Radarr and Sonarr";
    homepage = "https://github.com/Maikboarder/Playerr";
    license = lib.licenses.mit;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
    mainProgram = "playerr";
  };
})
