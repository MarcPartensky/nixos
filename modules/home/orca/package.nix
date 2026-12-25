# Orca (stablyai/orca): IDE that runs coding agents in parallel git worktrees.
#
# Not in nixpkgs yet (PRs NixOS/nixpkgs#585502 and #591444 are open); the
# layout below follows #585502. Drop this file for pkgs.orca-ide once merged.
#
# The official .deb is patched rather than running the AppImage: appimageTools
# starts the app in a bubblewrap FHS sandbox, where setuid binaries (sudo) no
# longer work, and every terminal and agent of Orca would inherit it.
# The bundled Electron is kept: nixpkgs 26.05 stops at electron_44, Orca ships 45.
{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
  dpkg,
  gobject-introspection,
  makeWrapper,
  wrapGAppsHook3,
  alsa-lib,
  at-spi2-core,
  bashNonInteractive,
  cairo,
  coreutils,
  cups,
  dbus,
  expat,
  gdk-pixbuf,
  glib,
  gtk3,
  libGL,
  libdrm,
  libgbm,
  libnotify,
  libpulseaudio,
  libsecret,
  libx11,
  libxcb,
  libxcomposite,
  libxdamage,
  libxext,
  libxfixes,
  libxkbcommon,
  libxkbfile,
  libxrandr,
  nspr,
  nss,
  pango,
  pciutils,
  pipewire,
  python3,
  systemd,
  vulkan-loader,
  wayland,
  xclip,
  xdg-utils,
  xdotool,
  xvfb,
}: let
  release = import ./release.nix;
  # Computer use runs resources/computer-use-linux/runtime.py, which imports
  # the Atspi, Gdk and GdkPixbuf typelibs through PyGObject.
  computerUsePython = python3.withPackages (ps: [ps.pygobject3]);
in
  stdenv.mkDerivation {
    pname = "orca-ide";
    inherit (release) version;

    src = fetchurl {
      url = "https://github.com/stablyai/orca/releases/download/v${release.version}/orca-ide_${release.version}_amd64.deb";
      hash = release.linuxHash;
    };

    nativeBuildInputs = [
      autoPatchelfHook
      dpkg
      gobject-introspection
      makeWrapper
      wrapGAppsHook3
    ];

    buildInputs = [
      alsa-lib
      at-spi2-core
      bashNonInteractive
      cairo
      cups
      dbus
      expat
      gdk-pixbuf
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
      libxkbfile
      libxrandr
      nspr
      nss
      pango
      stdenv.cc.cc.lib
      systemd
      vulkan-loader
    ];

    # Loaded with dlopen(), so invisible to autoPatchelf.
    runtimeDependencies = [
      libGL
      libnotify
      libpulseaudio
      libsecret
      pciutils
      pipewire
      systemd
      wayland
      gtk3
    ];

    # koffi also ships a musl build, never loaded here.
    autoPatchelfIgnoreMissingDeps = ["libc.musl-*.so.1"];

    # Two things must stay byte-identical, so nothing is patched globally:
    #   - resources/orcad-template: daemon builds installed on SSH hosts after a
    #     check against their sha256 manifest;
    #   - resources/runtime: a Bun single-file executable, whose payload
    #     patchelf may corrupt. It runs through nix-ld (profiles/common).
    dontAutoPatchelf = true;
    dontPatchELF = true;
    dontPatchShebangs = true;
    dontStrip = true;
    dontWrapGApps = true;
    dontConfigure = true;
    dontBuild = true;
    # Repackaging only, nothing is compiled: shipping the 250 MB source to a
    # remote builder would cost more than the build itself.
    preferLocalBuild = true;

    installPhase = ''
      runHook preInstall

      mkdir -p $out/lib $out/bin
      cp -r opt/Orca $out/lib/orca-ide
      cp -r usr/share $out/share
      # Useless without setuid: Chromium uses the user namespace sandbox.
      rm -f $out/lib/orca-ide/chrome-sandbox

      # SSH deploys check agent-browser against the same manifest, next to the
      # template: give them an unpatched copy (ORCA_ORCAD_TEMPLATE_PATH below).
      mkdir -p $out/libexec/orca-ide/orcad
      cp $out/lib/orca-ide/resources/agent-browser-linux-* $out/libexec/orca-ide/orcad/
      ln -s $out/lib/orca-ide/resources/{orcad-template,ripgrep} $out/libexec/orca-ide/orcad/

      substituteInPlace $out/share/applications/orca-ide.desktop \
        --replace-fail 'Exec=/opt/Orca/orca-ide' "Exec=$out/lib/orca-ide/orca-ide"

      runHook postInstall
    '';

    postFixup = ''
      addAutoPatchelfSearchPath $out/lib/orca-ide
      autoPatchelf -- \
        $(find $out/lib/orca-ide -mindepth 1 -maxdepth 1 ! -name resources) \
        $(find $out/lib/orca-ide/resources -mindepth 1 -maxdepth 1 ! -name orcad-template ! -name runtime)

      patchShebangs $out/lib/orca-ide/resources/bin/orca-ide
      makeWrapper $out/lib/orca-ide/resources/bin/orca-ide $out/bin/orca-ide \
        --suffix PATH : ${lib.makeBinPath [coreutils]}

      # Orca runs the computer use script with the first python3 of PATH: hand
      # it a script that re-executes runtime.py with PyGObject.
      makeWrapper ${lib.getExe computerUsePython} $out/libexec/orca-ide/computer-use \
        "''${gappsWrapperArgs[@]}" \
        --add-flags $out/lib/orca-ide/resources/computer-use-linux/runtime.py
      printf '%s\n' \
        'import os, sys' \
        "os.execv(\"$out/libexec/orca-ide/computer-use\", [\"computer-use\", *sys.argv[1:]])" \
        > $out/libexec/orca-ide/computer-use.py

      # orcad (default `orca-ide serve` runtime) looks for Electron only under
      # /opt/Orca, hence ORCA_SERVE_RUNTIME=electron.
      wrapProgram $out/lib/orca-ide/orca-ide \
        "''${gappsWrapperArgs[@]}" \
        --suffix PATH : ${lib.makeBinPath [computerUsePython glib xclip xdg-utils xdotool xvfb]} \
        --set-default ORCA_COMPUTER_DESKTOP_SCRIPT_PROVIDER_PATH $out/libexec/orca-ide/computer-use.py \
        --set-default ORCA_SERVE_RUNTIME electron \
        --set-default ORCA_ORCAD_TEMPLATE_PATH $out/libexec/orca-ide/orcad/orcad-template \
        --set-default ORCA_TELEMETRY_DISABLED 1
    '';

    meta = {
      description = "IDE for running coding agents in parallel git worktrees";
      homepage = "https://orca.dev";
      changelog = "https://github.com/stablyai/orca/releases/tag/v${release.version}";
      # Orca itself is MIT; the bundled claude-agent-sdk is proprietary.
      license = lib.licenses.mit;
      sourceProvenance = [lib.sourceTypes.binaryNativeCode];
      mainProgram = "orca-ide";
      platforms = ["x86_64-linux"];
    };
  }
