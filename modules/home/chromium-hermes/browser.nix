{ pkgs, lib }:
let
  # nixpkgs' Chromium is Linux only (meta.platforms), so macOS runs the
  # official signed release, pinned by hash. Bump version and hash together:
  #   nix store prefetch-file --json <url>
  darwinBrowser = pkgs.stdenvNoCC.mkDerivation (finalAttrs: {
    pname = "ungoogled-chromium-macos";
    version = "157.0.8103.78";
    src = pkgs.fetchurl {
      url = "https://github.com/ungoogled-software/ungoogled-chromium-macos/releases/download/${finalAttrs.version}-1.1/ungoogled-chromium_${finalAttrs.version}-1.1_arm64-macos.dmg";
      hash = "sha256-vf4O5R5Ht/9JyUd4xtmtsIpibfvWCJVwu7tFVBDxpBo=";
    };
    nativeBuildInputs = [ pkgs.undmg ];
    sourceRoot = ".";
    unpackPhase = "undmg $src";
    installPhase = ''
      runHook preInstall
      mkdir -p $out/Applications
      cp -R "Chromium.app" $out/Applications/
      runHook postInstall
    '';
    # The bundle is signed (hardened runtime, kill flag): the fixup phase
    # rewrites shebangs inside it (Resources/install.sh), which invalidates
    # the sealed signature and makes macOS SIGKILL every launch
    # ("a sealed resource is missing or invalid"). Nothing here needs
    # patching: leave the official build byte-for-byte intact.
    dontFixup = true;
    dontPatchShebangs = true;
    meta = {
      description = "Ungoogled Chromium for macOS (official release)";
      platforms = lib.platforms.darwin;
    };
  });
in {
  package = if pkgs.stdenv.isDarwin then darwinBrowser else pkgs.ungoogled-chromium;

  binary = if pkgs.stdenv.isDarwin
    then "Applications/Chromium.app/Contents/MacOS/Chromium"
    else "bin/chromium";
}
