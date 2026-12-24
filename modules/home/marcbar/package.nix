{pkgs}:
pkgs.rustPlatform.buildRustPackage {
  pname = "marcbar";
  version = "0.2.0";

  src = ./.;
  cargoLock.lockFile = ./Cargo.lock;

  nativeBuildInputs = [pkgs.pkg-config pkgs.makeWrapper];
  buildInputs = [
    pkgs.gtk4
    pkgs.gtk4-layer-shell
  ];

  # The tools src/sys.rs drives. Suffix: the system's own versions win, these
  # only fill the gaps of the user manager's PATH.
  postFixup = ''
    wrapProgram $out/bin/marcbar --suffix PATH : ${pkgs.lib.makeBinPath [
      pkgs.bluez
      pkgs.brightnessctl
      pkgs.networkmanager
      pkgs.power-profiles-daemon
      pkgs.wireplumber
    ]}
  '';

  meta = {
    description = "macOS-style menu bar for niri (icons + hover panels), Rust/GTK4 layer-shell";
    mainProgram = "marcbar";
  };
}
