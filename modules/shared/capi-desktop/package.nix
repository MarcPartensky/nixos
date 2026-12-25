# capi, the desktop app: one window over https://capi.intra.marcpartensky.com,
# same code on macOS and Linux.
#
# Tauri 2 (Rust): the page is rendered by the engine of the system, WKWebView or
# WebKitGTK, so there is no bundled browser to ship and update like Electron.
# Tauri 3 is still in alpha.
{
  lib,
  stdenv,
  rustPlatform,
  cargo-tauri,
  pkg-config,
  wrapGAppsHook3,
  glib-networking,
  gst_all_1,
  webkitgtk_4_1,
}:
rustPlatform.buildRustPackage {
  pname = "capi-desktop";
  version = (lib.importTOML ./Cargo.toml).package.version;

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./Cargo.toml
      ./Cargo.lock
      ./Info.plist
      ./build.rs
      ./capi.desktop
      ./icons
      ./src
      ./tauri.conf.json
      ./ui
    ];
  };
  cargoLock.lockFile = ./Cargo.lock;

  nativeBuildInputs =
    [cargo-tauri.hook]
    ++ lib.optionals stdenv.hostPlatform.isLinux [pkg-config wrapGAppsHook3];

  buildInputs = lib.optionals stdenv.hostPlatform.isLinux [
    webkitgtk_4_1
    # TLS of WebKitGTK: without it every https page fails to load.
    glib-networking
    # Audio and video of the apps (Jellyfin, Feishin, voice).
    gst_all_1.gstreamer
    gst_all_1.gst-plugins-base
    gst_all_1.gst-plugins-good
    gst_all_1.gst-plugins-bad
    gst_all_1.gst-libav
  ];

  # Named after the app_id of the window, so that the desktop finds its icon.
  postInstall = lib.optionalString stdenv.hostPlatform.isLinux ''
    mv $out/share/applications/Capi.desktop $out/share/applications/capi.desktop
  '';

  meta = {
    description = "Desktop window over capi.intra.marcpartensky.com";
    mainProgram = "capi";
    platforms = ["aarch64-darwin" "x86_64-linux"];
  };
}
