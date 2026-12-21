{pkgs}:
pkgs.rustPlatform.buildRustPackage {
  pname = "marcbar";
  version = "0.1.0";

  src = ./.;
  cargoLock.lockFile = ./Cargo.lock;

  nativeBuildInputs = [pkgs.pkg-config];
  buildInputs = [
    pkgs.gtk4
    pkgs.gtk4-layer-shell
  ];

  meta = {
    description = "macOS-style menu bar for niri (finances + AI usage), Rust/GTK4 layer-shell";
    mainProgram = "marcbar";
  };
}
